;;; The drivers under test in the Guix Hurd guest, their test matrices, and
;;; what those expect from a guest. Everything here is pinned, so a change in
;;; the repositories it comes from cannot break these tests.
(define-module (hurdkit packages virtio)
  #:use-module (guix build-system copy)
  #:use-module (guix build-system gnu)
  #:use-module (guix build-system trivial)
  #:use-module (guix gexp)
  #:use-module (guix git-download)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (gnu packages cross-base)
  #:use-module (gnu packages hurd)
  #:use-module (gnu packages xorg)
  #:use-module (hurdkit packages hurd)
  #:use-module (hurdkit utils))

(define %virtio-commit "9939365b4ec75e459765104f9d4e2f841dab1445")

;; These are source/header inputs to a cross build, not a native Hurd toolchain.
;; In particular the Hurd core-header union contains the .defs consumed by MIG.
(define (native-cross-input label package)
  (list label
        (with-parameters ((%current-target-system #f))
          (gexp-input package #:native? #t))))

(define-public hurd-virtio-headers
  (package
    (name "hurd-virtio-headers")
    (version (package-version hurd-headers))
    (source #f)
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build union))
      #:builder
      #~(begin
          (use-modules (guix build union))
          (union-build #$output
                       (list #+(with-parameters ((%current-target-system #f))
                                 (cross-kernel-headers "x86_64-pc-gnu"))
                             #+(package-source hurd-headers)
                             #+(package-source gnumach-headers)))
          ;; The network driver compiles libbpf in, and Hurdkit's own build
          ;; takes it from Hurdkit's Hurd, so the directory comes from
          ;; there.  The rest stays the tree of the Hurd whose libraries the
          ;; drivers link against.
          (let ((libbpf (string-append #$output "/libbpf")))
            (delete-file libbpf)
            (symlink (string-append #+(package-source hurd-hurdkit) "/libbpf")
                     libbpf)))))
    (supported-systems '("x86_64-linux" "x86_64-gnu"))
    (home-page "https://www.gnu.org/software/hurd/")
    (synopsis "Cross Hurd headers and MIG definitions for virtio")
    (description "The guest's Hurd headers, Mach headers, and source definitions
needed to generate and compile the virtio Mach-device server.  The libbpf
directory is the one of Hurdkit's Hurd.")
    (license (package-license hurd-headers))))

(define-public hurdkit-virtio
  (package
    (name "hurdkit-virtio")
    (version (git-version "0" "1" %virtio-commit))
    (source
     (origin
       (method git-fetch)
       (uri (git-reference
             (url "https://github.com/hurdkit/virtio.git")
             (commit %virtio-commit)))
       (file-name (git-file-name name version))
       (sha256
        (base32 "0s45liic8rnnca6q988apks49lqvrfdqz3ckb6vrb9bj24hbfhb6"))))
    (build-system gnu-build-system)
    (arguments
     (list
      #:tests? #f
      #:make-flags
      #~(list (string-append "CC=" #$(cc-for-target))
              (string-append "HURD_SRC=" #$hurd-virtio-headers))
      #:phases
      #~(modify-phases %standard-phases
          (delete 'configure)
          (add-before 'build 'set-mig-tools
            (lambda* (#:key inputs native-inputs #:allow-other-keys)
              (let* ((all-inputs (append (or native-inputs '()) inputs))
                     (find-input
                      (lambda (name)
                        (let ((entry (assoc name all-inputs)))
                          (unless entry (error "missing input" name))
                          (cdr entry))))
                     (prefix (find-input "hurd-virtio-headers"))
                     (mig (find-input "cross-mig")))
                (setenv "HURD_PREFIX" prefix)
                (setenv "MIG"
                        (string-append mig "/bin/x86_64-pc-gnu-mig"))
                (setenv "MIG_CPP"
                        (string-append #$(cc-for-target)
                                       " -E -x c")))))
          (add-before 'build 'clean-generated-files
            (lambda* (#:key make-flags #:allow-other-keys)
              (apply invoke "make" (append make-flags (list "clean")))))
          (add-after 'build 'build-virtio-blk-static
            (lambda* (#:key inputs make-flags #:allow-other-keys)
              ;; The bootstrap disk server: a statically linked
              ;; virtio-blk with the libmachdev adapter, the way
              ;; hurdkit's toolchain target links it.  The objects are the
              ;; datapath ones plus virtio-blk-machdev.o, NOT the libports
              ;; translator objects (virtio-blk-serve.o, virtio-serve.o,
              ;; deviceServer.o, notifyServer.o), whose trivfs hooks and
              ;; ds_device_* symbols would collide with libmachdev's.
              (let ((cc (string-append #$(cc-for-target)))
                    (hurdlib (string-append (assoc-ref inputs "hurd") "/lib"))
                    (pcilib (string-append (assoc-ref inputs "libpciaccess-static") "/lib"))
                    (objs '("virtio-blk" "virtio-blk-dev" "virtio-blk-req"
                            "virtio-blk-hurd" "virtio-blk-machdev" "virtio-pool"
                            "virtio-pci" "virtio-pci-modern" "virtio-queue")))
                (apply invoke "make"
                       (append make-flags (list "legacy/virtio-blk-machdev.o")))
                (apply invoke cc "-static"
                       (string-append "-L" hurdlib)
                       (string-append "-L" pcilib)
                       (append
                        (map (lambda (o) (string-append "legacy/" o ".o")) objs)
                        (list "-o" "virtio-blk.static" "-pthread"
                              "-Wl,--start-group"
                              "-lmachdev" "-lshouldbeinlibc" "-lihash"
                              "-lports" "-liohelp" "-lfshelp"
                              "-ltrivfs" "-lpciaccess"
                              "-lhurduser" "-lmachuser" "-lirqhelp"
                              "-Wl,--end-group"))))))
          (replace 'install
            (lambda _
              (let ((bin (string-append #$output "/bin"))
                    (console (string-append #$output "/lib/hurd/console")))
                ;; The default build is the INTx-only one, whose objects and
                ;; binaries live in legacy/ ("Makefile": VIRTIO_BUILD_DIR).
                (for-each
                 (lambda (binary)
                   (install-file (string-append "legacy/" binary) bin))
                 '("virtio-9p" "virtio-balloon" "virtio-blk" "vblk-client"
                   "virtio-net" "vnet-client" "virtio-gpu" "virtio-input"
                   "virtio-serial" "vser-client" "virtio-vsock"
                   "vvsock-client" "virtio-modern-test"))
                ;; The bootstrap disk server, linked statically with the
                ;; libmachdev adapter (built in the phase above).
                (install-file "virtio-blk.static" bin)
                ;; The console-client modules.  The console client loads
                ;; $driver$CONSOLE_SONAME_SUFFIX from this directory
                ;; (console-client/Makefile), with the driver name and the
                ;; soname that the Makefile gives each module.
                (mkdir-p console)
                (copy-file "legacy/virtio-gpu-console.so"
                           (string-append console "/virtio_gpu.so.0.3"))
                (copy-file "legacy/virtio-input-console.so"
                           (string-append console "/virtio_input.so.0.3"))))))))
    (native-inputs
     (list (list "cross-mig" (cross-mig (%current-target-system)))
           (native-cross-input "hurd-virtio-headers" hurd-virtio-headers)))
    (inputs (list hurd libirqhelp libpciaccess-static))
    (supported-systems '("x86_64-gnu"))
    (home-page "https://github.com/hurdkit/virtio")
    (synopsis "Hurdkit virtio-9p, balloon, block and network drivers")
    (description "Build the shared Hurdkit virtio transport, the 9p
translator, the balloon daemon, the block and network drivers with their
Mach-device clients, the GPU, input, serial and vsock drivers with their
clients, the modern-transport test program, and the console-client GPU and
input modules.  MIG generates the device server stubs; the network driver
compiles the libbpf of Hurdkit's Hurd in.")
    (license license:gpl3+)))

;; The 9P2000.L client translator that mounts a virtio-9p share.
(define %9pfs-commit "b484d0709eeb69529d88af3452dd13b3bd66e987")

(define-public hurd-9pfs
  (package
    (name "hurd-9pfs")
    (version (git-version "0" "1" %9pfs-commit))
    (source
     (origin
       (method git-fetch)
       (uri (git-reference
             (url "https://github.com/hurdkit/9pfs.git")
             (commit %9pfs-commit)))
       (file-name (git-file-name "9pfs" version))
       (sha256
        (base32 "0njvlkhhcqcm9di82vjf0sbxwi4fagp6m50l74zczh84dqqicx1l"))))
    (build-system gnu-build-system)
    (arguments
     (list
      #:tests? #f
      #:make-flags
      #~(list (string-append "CC=" #$(cc-for-target))
              #$(string-append "MIG=" (or (%current-target-system) "")
                               (if (%current-target-system) "-mig" "mig"))
              ;; GNU ld does not resolve 9pfs's references through a
              ;; dependency of libc ("DSO missing from command line"), so
              ;; libhurduser and libmachuser are named.
              "LIBS=shouldbeinlibc ihash ports iohelp fshelp pager hurduser machuser")
      #:phases
      #~(modify-phases %standard-phases
          (delete 'configure)
          (replace 'install
            (lambda _
              (install-file "9pfs" (string-append #$output "/bin")))))))
    (native-inputs
     (list (if (%current-target-system)
               (cross-mig (%current-target-system))
               mig)))
    (inputs (list hurd))
    (supported-systems '("x86_64-gnu" "i586-gnu"))
    (home-page "https://github.com/hurdkit/9pfs")
    (synopsis "9P2000.L client translator for the Hurd")
    (description "9pfs is a Hurd translator that mounts a directory exported
by a 9P2000.L server, such as QEMU's virtio-9p device.")
    (license license:gpl3+)))

;; The driver test matrices of the hurdkit repository as of this commit.
;; scripts/guix_virtio_test.sh runs this snapshot against the
;; drivers pinned above. To move to newer matrices, change the commit and
;; the hash here, then adapt guix_virtio_test.sh to what they expect.
;; (hurdkit packages tests) builds Hurdkit's test programs from the same
;; checkout.
(define %matrices-commit "4a510f7e0f260e84c34fe6fbbc4cda65fdf18e14")

(define-public hurdkit-virtio-matrices
  (package
    (name "hurdkit-virtio-matrices")
    (version (git-version "0" "1" %matrices-commit))
    (source
     (origin
       (method git-fetch)
       (uri (git-reference
             (url "https://github.com/hurdkit/hurdkit.git")
             (commit %matrices-commit)))
       (file-name (git-file-name name version))
       (sha256
        (base32 "0lv86zdz53gacw9ai1d4zsynq902z2vydzfm1a1vx52jpmsf5bb4"))))
    (build-system copy-build-system)
    (arguments
     (list #:install-plan
           #~'(("scripts" "share/hurdkit-virtio-matrices"
                #:include-regexp ("/virtio_[a-z_]*\\.py$")))))
    (home-page "https://github.com/hurdkit/hurdkit")
    (synopsis "Hurdkit's virtio driver test matrices at a pinned commit")
    (description "The Python test matrices of Hurdkit's virtio drivers and
the module they share, for a host that runs them against a guest over SSH.")
    (license license:gpl3+)))

;; The matrices start daemons with setsid and end with poweroff. The Guix
;; guest has neither command, so the driver-test guest gets these two.
(define-public hurdkit-guest-compat
  (package
    (name "hurdkit-guest-compat")
    (version "0.1")
    (source (local-file (hurdkit-file "guix" "compat") "hurdkit-guest-compat"
                        #:recursive? #t))
    (build-system gnu-build-system)
    (arguments
     (list
      #:tests? #f
      #:phases
      #~(modify-phases %standard-phases
          (delete 'configure)
          (replace 'build
            (lambda _
              (invoke #$(cc-for-target) "-O2" "-Wall" "-Wextra"
                      "-o" "setsid" "setsid.c")))
          (replace 'install
            (lambda _
              (let ((bin (string-append #$output "/bin")))
                (install-file "setsid" bin)
                (install-file "poweroff" bin)))))))
    (supported-systems '("x86_64-gnu" "i586-gnu"))
    (home-page "https://github.com/hurdkit/hurdkit")
    (synopsis "setsid and poweroff commands for the Guix Hurd test guest")
    (description "@command{setsid} runs a program in a new session.
@command{poweroff} shuts the Hurd down with the Shepherd's @command{halt}.")
    (license license:gpl3+)))
