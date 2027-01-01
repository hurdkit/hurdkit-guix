;;; A GHC that runs on the 64-bit Hurd.
;;;
;;; The same cross build as ghc-for-hurd (hurdkit packages haskell), with two
;;; more patches: hadrian builds the stage 1 programs with the cross compiler
;;; instead of copying its own, and counts the Hurd among the systems that
;;; get an interpreter (GHCi and Template Haskell).  The compiler is linked
;;; dynamically, so splices load packages through the system's dynamic
;;; loader, and it comes with the profiling and dynamic ways of its
;;; libraries, as a GHC built on Linux does.
;;;
;;; Two packages: ghc-on-hurd-bindist is the long compilation and holds
;;; hadrian's binary distribution; ghc-on-hurd installs that.  A fault in the
;;; installation then does not cost the compilation again.
;;;
;;; The installed compiler's settings name gcc, ld, ar and ranlib without a
;;; directory, to be found on the guest's PATH, and its wrapper scripts run
;;; /bin/sh.  Nothing in it runs on the build machine.
(define-module (hurdkit packages haskell-native)
  #:use-module (guix build-system gnu)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (hurdkit packages haskell)
  #:use-module (hurdkit utils))

(define %hurd-triplet "x86_64-pc-gnu")

;; The cross toolchain of ghc-for-hurd, which the installation configures
;; the binary distribution with.
(define %hurd-cross-gcc
  (@@ (hurdkit packages haskell) %hurd-cross-gcc))
(define %hurd-cross-binutils
  (@@ (hurdkit packages haskell) %hurd-cross-binutils))
(define %hurd-cross-libc
  (@@ (hurdkit packages haskell) %hurd-cross-libc))

;; The Mach headers, which the cross gcc does not search by itself.
(define %hurd-core-headers
  (car (cdr (assoc "kernel-headers"
                   (package-propagated-inputs %hurd-cross-libc)))))

;; Where the installed compiler's shared libraries are, under its output.
(define %libraries
  "/lib/x86_64-pc-gnu-ghc-9.10.2/lib/x86_64-hurd-ghc-9.10.2")

;; Stands for the output of ghc-on-hurd while the compilation links its
;; programs: a store name of the same length, made of letters which no store
;; hash has.
(define %placeholder
  (string-append (make-string 32 #\e) "-ghc-on-hurd-9.10.2"))

(define-public ghc-on-hurd-bindist
  (package
    (inherit ghc-for-hurd)
    (name "ghc-on-hurd-bindist")
    (outputs '("out"))
    (source
     (origin
       (inherit (package-source ghc-for-hurd))
       (patches
        (append (origin-patches (package-source ghc-for-hurd))
                (list (local-file (hurdkit-patch "ghc-hurd-interpreter.patch"))
                      (local-file
                       (hurdkit-patch
                        "ghc-cross-native-programs.patch")))))))
    (arguments
     (substitute-keyword-arguments (package-arguments ghc-for-hurd)
       ((#:phases phases)
        #~(modify-phases #$phases
            ;; hadrian's programs find their libraries through $ORIGIN.  The
            ;; Hurd's dynamic linker expands it for shared objects, but for
            ;; the program itself only from LD_ORIGIN_PATH (glibc's generic
            ;; elf/dl-origin.c), so name the directory as well: that of the
            ;; installed compiler, under the placeholder.
            (replace 'fix-iserv-rpath
              (lambda* (#:key outputs #:allow-other-keys)
                (mkdir-p "_build")
                (call-with-output-file "_build/hadrian.settings"
                  (lambda (port)
                    (format port
                            "stage1.*.ghc.link.opts += -optl-Wl,-rpath,~a/~a~a~%"
                            (dirname (assoc-ref outputs "out"))
                            #$%placeholder
                            #$%libraries)))))
            ;; hadrian's default flavour, the one a GHC on Linux is built
            ;; with: profiling and dynamic libraries, dynamic programs.  Not
            ;; ghc-for-hurd's "+profiled_ghc": hadrian counts stage 1
            ;; programs as profiled then, and refuses profiled and dynamic.
            (replace 'build
              (lambda* (#:key (parallel-build? #f) (make-flags '())
                        #:allow-other-keys)
                (apply invoke "_build/bin/hadrian"
                       `("binary-dist-dir"
                         ,@(if parallel-build?
                               (list (string-append
                                      "-j" (number->string
                                            (parallel-job-count))))
                               '())
                         ,@make-flags))))
            (replace 'install
              (lambda* (#:key outputs #:allow-other-keys)
                (copy-recursively
                 (string-append "_build/bindist/ghc-9.10.2-" #$%hurd-triplet)
                 (string-append (assoc-ref outputs "out")
                                "/share/ghc-bindist"))))
            ;; These look at an installed compiler.
            (delete 'remove-unnecessary-references)
            (delete 'replace-$pkgroot)
            (delete 'check-settings-tools)
            (delete 'check-linked-program)))))
    (synopsis "Binary distribution of a GHC that runs on the Hurd")
    (description
     "Hadrian's binary distribution of GHC 9.10 for x86_64-pc-gnu, built on
Linux by a cross compiler from the same source.  ghc-on-hurd installs
it.")))

(define-public ghc-on-hurd
  (package
    (name "ghc-on-hurd")
    (version "9.10.2")
    (source #f)
    (build-system gnu-build-system)
    (arguments
     (list
      #:tests? #f
      #:phases
      #~(modify-phases %standard-phases
          (replace 'unpack
            (lambda _
              (copy-recursively
               (string-append #$ghc-on-hurd-bindist "/share/ghc-bindist")
               "bindist")
              (for-each make-file-writable
                        (find-files "bindist"
                                    (lambda (file stat)
                                      (not (eq? 'symlink (stat:type stat))))
                                    #:directories? #t))
              (chdir "bindist")))
          (delete 'bootstrap)
          (add-after 'unpack 'name-the-output
            (lambda* (#:key outputs #:allow-other-keys)
              (let ((name (basename (assoc-ref outputs "out"))))
                (unless (= (string-length name)
                           (string-length #$%placeholder))
                  (error "the placeholder has another length" name))
                (unless (zero? (system* "grep" "-rqF" #$%placeholder "."))
                  (error "nothing names the placeholder"))
                ;; An edit of equal length leaves the ELF files' layout.
                (invoke "sh" "-c"
                        (string-append
                         "grep -rlZF " #$%placeholder " . "
                         "| LC_ALL=C xargs -0 -r sed -i 's|"
                         #$%placeholder "|" name "|g'"))
                (when (zero? (system* "grep" "-rqF" #$%placeholder "."))
                  (error "the placeholder is still there")))))
          (replace 'configure
            (lambda* (#:key inputs outputs #:allow-other-keys)
              (define (tool name)
                (search-input-file
                 inputs
                 (string-append "bin/" #$%hurd-triplet "-" name)))
              ;; configure runs further scripts with $CONFIG_SHELL, else
              ;; /bin/sh, which the build environment does not have.
              (define shell
                (which "bash"))
              (setenv "CONFIG_SHELL" shell)
              (setenv "SHELL" shell)
              ;; make install writes it anew, for the compiler's own system.
              (delete-file "lib/settings")
              (setenv "CROSS_C_INCLUDE_PATH"
                      (string-append #$(file-append %hurd-core-headers
                                                    "/include")
                                     ":"
                                     #$(file-append %hurd-cross-libc
                                                    "/include")))
              (invoke shell "configure"
                      (string-append "--prefix=" (assoc-ref outputs "out"))
                      (string-append "--target=" #$%hurd-triplet)
                      "--disable-distro-toolchain"
                      (string-append "CC=" (tool "gcc"))
                      (string-append "CXX=" (tool "g++"))
                      (string-append "LD=" (tool "ld"))
                      (string-append "AR=" (tool "ar"))
                      (string-append "RANLIB=" (tool "ranlib"))
                      (string-append "NM=" (tool "nm")))))
          ;; hadrian picks a wrapper script's body by the program's name,
          ;; which the target prefix keeps it from recognising: ghci would
          ;; not be interactive, and runhaskell and ghci would name programs
          ;; that do not exist.  Write the bodies a native build gets.
          ;; A program prints the name it was started by, and a native build
          ;; starts it under its own name: name-the-programs makes those
          ;; links beside the target-prefixed programs, and the wrappers
          ;; here start the links, so ghc, ghci, ghc-pkg, runghc and
          ;; runhaskell say what they say on Linux.
          (add-after 'configure 'write-wrappers
            (lambda _
              (define (versioned name)
                (string-append #$%hurd-triplet "-" name "-9.10.2"))
              (define (own name)
                (string-append "\"$exedir/" name "-9.10.2\""))
              ;; runghc and runhaskell start the compiler by the link a native
              ;; build has beside it, not by its versioned name.
              (define compiler "\"$exedir/ghc\"")
              (define ghc (own "ghc"))
              (define (wrapper name body)
                (let ((file (string-append "wrappers/" (versioned name))))
                  (unless (file-exists? file)
                    (error "the bindist has no such wrapper" file))
                  (call-with-output-file file
                    (lambda (port)
                      (format port "exec ~a ${1+\"$@\"}~%" body)))))
              (wrapper "ghc" (string-append ghc " -B\"$libdir\""))
              (wrapper "ghci"
                       (string-append ghc " -B\"$libdir\" --interactive"))
              (wrapper "ghc-pkg"
                       (string-append
                        (own "ghc-pkg")
                        " --global-package-db \"$libdir/package.conf.d\""))
              (for-each
               (lambda (name)
                 (wrapper name
                          (string-append (own name) " -f " compiler)))
               '("runghc" "runhaskell"))))
          (delete 'build)
          (replace 'install
            (lambda* (#:key outputs #:allow-other-keys)
              (define out
                (assoc-ref outputs "out"))
              ;; The package database is updated with the ghc-pkg just
              ;; installed, which runs on the Hurd only: use the cross
              ;; compiler's, of the same version.
              (substitute* "Makefile"
                (("'\\$\\(DESTDIR\\)\\$\\(ActualBinsDir\\)/\\$\\(CrossCompilePrefix\\)ghc-pkg'")
                 #$(file-append ghc-for-hurd "/bin/x86_64-pc-gnu-ghc-pkg")))
              (when (zero? (system* "grep" "-F"
                                    "$(CrossCompilePrefix)ghc-pkg'"
                                    "Makefile"))
                (error "the bindist still runs the installed ghc-pkg"))
              ;; make's own SHELL goes into the wrappers' first lines.
              (invoke "make" "install"
                      (string-append "SHELL=" (which "bash")))
              ;; The settings of a compiler that runs on the Hurd.
              (for-each
               (lambda (settings)
                 (substitute* settings
                   (("\"(/gnu/store/[^\"]*/bin/)?x86_64-pc-gnu-(gcc|g\\+\\+|cpp|ld|ld\\.bfd|ld\\.gold|ar|ranlib|nm|strip|readelf|objdump)\""
                     all directory program)
                    (string-append "\"" program "\""))
                   (("\\(\"cross compiling\", \"YES\"\\)")
                    "(\"cross compiling\", \"NO\")"))
                 (invoke "cat" settings))
               (find-files out "^settings$"))
              (for-each
               (lambda (program)
                 (let ((prefixed (string-append "x86_64-pc-gnu-" program)))
                   (when (file-exists? (string-append out "/bin/" prefixed))
                     (symlink prefixed
                              (string-append out "/bin/" program)))))
               '("ghc" "ghci" "ghc-pkg" "runghc" "runhaskell" "hsc2hs"
                 "hpc" "hp2ps"))))
          ;; A program says its own name in its messages and in its help,
          ;; and takes it from the name it was started by: on Linux
          ;; "ghc-pkg-9.10.2: unrecognized option" and "Usage:
          ;; hsc2hs-ghc-9.10.2 [OPTIONS]", while here the target prefix is
          ;; in it.  A native build has each program beside the
          ;; target-prefixed one under the name it starts (runhaskell is a
          ;; link to runghc there too), so make those links and let the
          ;; wrappers start them.
          (add-after 'install 'name-the-programs
            (lambda* (#:key outputs #:allow-other-keys)
              (use-modules (ice-9 rdelim))
              (define out (assoc-ref outputs "out"))
              (define exedir
                (string-append out "/lib/x86_64-pc-gnu-ghc-9.10.2/bin"))
              ;; (the name a native build starts . the program built here).
              ;; hpc is here because it says its name in a runtime error
              ;; ("hpc: can not find MODULE in ./.hpc", tests/hpc), not only
              ;; in its option errors, which are hard-coded.
              (define programs
                '(("ghc-9.10.2"       . "x86_64-pc-gnu-ghc-9.10.2")
                  ("ghc-pkg-9.10.2"   . "x86_64-pc-gnu-ghc-pkg-9.10.2")
                  ("runghc-9.10.2"    . "x86_64-pc-gnu-runghc-9.10.2")
                  ("runhaskell-9.10.2" . "x86_64-pc-gnu-runghc-9.10.2")
                  ("hsc2hs-ghc-9.10.2" . "x86_64-pc-gnu-hsc2hs-ghc-9.10.2")
                  ("hpc-ghc-9.10.2"   . "x86_64-pc-gnu-hpc-ghc-9.10.2")
                  ("hp2ps-ghc-9.10.2" . "x86_64-pc-gnu-hp2ps-ghc-9.10.2")))
              (define wrappers
                (find-files (string-append out "/bin")
                            (lambda (file stat)
                              (eq? 'regular (stat:type stat)))))
              (define (mentions? file text)
                "Does FILE have a line which contains TEXT?"
                (call-with-input-file file
                  (lambda (port)
                    (let loop ((line (read-line port)))
                      (cond ((eof-object? line) #f)
                            ((string-contains line text) #t)
                            (else (loop (read-line port))))))))
              (for-each
               (lambda (program)
                 (let ((own (car program))
                       (built (cdr program)))
                   (unless (file-exists? (string-append exedir "/" built))
                     (error "no such program" built))
                   (unless (file-exists? (string-append exedir "/" own))
                     (symlink built (string-append exedir "/" own)))
                   ;; A wrapper which started the target-prefixed program
                   ;; starts the link now.
                   (for-each
                    (lambda (wrapper)
                      (substitute* wrapper
                        (((string-append "\"([^\"]*/)" built "\"")
                          all directory)
                         (string-append "\"" directory own "\""))))
                    wrappers)
                   ;; No wrapper starts it under the target-prefixed name.
                   (for-each
                    (lambda (wrapper)
                      (when (mentions? wrapper (string-append built "\""))
                        (error "a wrapper still names the prefixed program"
                               wrapper built)))
                    wrappers)))
               programs)
              ;; The name a native build's own programs are started by, so a
              ;; program which runs the compiler says "ghc" and not the
              ;; target-prefixed name.
              (unless (file-exists? (string-append exedir "/ghc"))
                (symlink "x86_64-pc-gnu-ghc-9.10.2"
                         (string-append exedir "/ghc")))))
          ;; The compiler starts its external interpreter as ghc-iserv,
          ;; ghc-iserv-prof or ghc-iserv-dyn beside its libraries, whatever
          ;; prefix its own programs have.
          (add-after 'install 'name-the-external-interpreter
            (lambda* (#:key outputs #:allow-other-keys)
              (let ((bin (string-append (assoc-ref outputs "out")
                                        "/lib/x86_64-pc-gnu-ghc-9.10.2/bin/")))
                (for-each
                 (lambda (way)
                   (let ((made (string-append "x86_64-pc-gnu-ghc-iserv" way)))
                     (unless (file-exists? (string-append bin made))
                       (error "no external interpreter" made))
                     (symlink made (string-append bin "ghc-iserv" way))))
                 '("" "-prof" "-dyn")))))
          (add-after 'patch-shebangs 'use-guest-shell
            (lambda* (#:key outputs #:allow-other-keys)
              (for-each
               (lambda (script)
                 (substitute* script
                   (("^#!/gnu/store/[^ ]*/bin/(bash|sh)") "#!/bin/sh")))
               (find-files (string-append (assoc-ref outputs "out") "/bin")
                           (lambda (file stat)
                             (eq? 'regular (stat:type stat)))))))
          (add-after 'strip 'check-installation
            (lambda* (#:key inputs outputs #:allow-other-keys)
              (let* ((out (assoc-ref outputs "out"))
                     (bin (string-append
                           out "/lib/x86_64-pc-gnu-ghc-9.10.2/bin"))
                     (readelf (search-input-file
                               inputs "bin/x86_64-pc-gnu-readelf")))
                (invoke "ls" "-l" bin (string-append out "/bin"))
                (for-each
                 (lambda (name)
                   (let ((wrapper (string-append out "/bin/" name)))
                     ;; #f for a dangling link too.
                     (unless (file-exists? wrapper)
                       (error "no such command" wrapper))
                     (invoke "cat" wrapper)))
                 '("ghc" "ghci" "ghc-pkg" "runghc" "runhaskell"))
                (for-each
                 (lambda (name)
                   (unless (file-exists? (string-append bin "/" name))
                     (error "no such program" name)))
                 '("ghc-iserv" "ghc-iserv-prof" "ghc-iserv-dyn"))
                ;; The shared libraries, and the profiling way without which
                ;; nothing links with -prof.
                (for-each
                 (lambda (pattern)
                   (let ((found (find-files out pattern)))
                     (format #t "INSTALLED ~a: ~a file(s)~%"
                             pattern (length found))
                     (when (null? found)
                       (error "no installed file matches" pattern))))
                 '("^libHSghc-.*\\.so$"
                   "^libHSbase-[^_]*_p\\.a$"
                   "^libHSrts-[^_]*_p\\.a$"
                   "^libHSrts-[^_]*_thr_p\\.a$"))
                (for-each
                 (lambda (program)
                   (let ((file (string-append bin "/x86_64-pc-gnu-" program)))
                     (invoke "sh" "-c"
                             (string-append
                              readelf " -d " file
                              " | tee needed.txt"
                              " | grep -E 'NEEDED|RUNPATH'"))
                     (unless (zero? (system* "grep" "-q" "libc\\.so\\.0\\.3"
                                             "needed.txt"))
                       (error "not a program for the Hurd" file))
                     (unless (zero? (system* "grep" "-q" "-F"
                                             (string-append out #$%libraries)
                                             "needed.txt"))
                       (error "no absolute runpath to the libraries" file))))
                 '("ghc-9.10.2" "ghc-pkg-9.10.2"))
                (for-each
                 (lambda (settings)
                   ;; A command in the store is a program of the build
                   ;; machine.
                   (when (zero? (system* "grep" "-E"
                                         "command\", \"/gnu/store/" settings))
                     (error "settings name build machine programs" settings))
                   (for-each
                    (lambda (entry)
                      (unless (zero? (system* "grep" "-q" "-F" entry settings))
                        (error "settings lack an entry" settings entry)))
                    '("(\"cross compiling\", \"NO\")"
                      "(\"Use interpreter\", \"YES\")"
                      "(\"C compiler command\", \"gcc\")")))
                 (find-files out "^settings$"))))))))
    (native-inputs
     (list %hurd-cross-gcc %hurd-cross-binutils %hurd-cross-libc))
    (supported-systems '("x86_64-linux"))
    (home-page (package-home-page ghc-for-hurd))
    (synopsis "The Glasgow Haskell Compiler, running on the Hurd")
    (description
     "GHC 9.10 for x86_64-pc-gnu with GHCi and Template Haskell, built on
Linux by a cross compiler from the same source.  It needs a C toolchain on
the PATH of the system it runs on.")
    (license (package-license ghc-for-hurd))))
