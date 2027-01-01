;;; The GNU Mach, Hurd, glibc and virtio drivers of branch open-requests of our
;;; forks, for operating-system-on-hurdkit with #:guest 'open-requests.
(define-module (hurdkit packages open-requests)
  #:use-module (gnu packages cross-base)
  #:use-module (guix gexp)
  #:use-module (guix git-download)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (hurdkit packages hurd)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit packages upstream-fixes)
  #:use-module (hurdkit packages virtio)
  #:use-module (hurdkit utils)
  #:use-module (srfi srfi-1)
  #:export (gnumach-hurdkit-smp/open-requests
            hurd-hurdkit/open-requests
            hurdkit-virtio/open-requests
            glibc-hurdkit-cross/open-requests
            with-open-requests))

;;; THE ONE PLACE OF THE PINS: branch open-requests of
;;; https://github.com/77787777778777/PROJECT.  Move a pin's commit and nar hash
;;; together: unpack `git archive COMMIT` into an empty directory and run
;;; `guix hash -S nar -x DIR`.  Upstream's fixes come from (hurdkit packages
;;; upstream-fixes); one whose commit is already in a pin is left out there.
(define %gnumach-open-requests-commit "48024995aa46bdec6621081f3fcbfb9e69fa83f1")
(define %gnumach-open-requests-hash
  "11mrjqb8jf834lyj8mw0l56xpxy7gczcb3zjhiy8xy816piamfah")

(define %hurd-open-requests-commit "7d9e9cbd0521386c8fb4371e6a238b4186bb0b27")
(define %hurd-open-requests-hash
  "0a3rif8x2yjmjsa8riq5hy7mpvlmf8jlg50i8hc07a9bcgvnql5i")

(define %glibc-open-requests-commit "7509a71417af7e2c637fc513d71360fc7135b0d4")
(define %glibc-open-requests-hash
  "04ya858kkip934b49y4xzv82fgryyna9c14g21r6p8ki35r3hjgw")

(define %virtio-open-requests-commit "67f2765d4b3771b0994e297a1ba07b75da71554b")
(define %virtio-open-requests-hash
  "0q7xp173jfshq6gyp6b1sfxxq9nzdmfs4ada4ynk7mqn33fs9mpv")

(define %fork-url-base "https://github.com/77787777778777/")

(define (%older-toolchain-patch? patch)
  (member (basename patch)
          '("hurd-bpf-opcodes.patch"
            "hurd-task-max-priority.patch"
            "hurd-vm-page-read-if-present.patch"
            "hurd-fstests-libpthread.patch")))

;; The packages below have the names of the pinned ones, and which version is
;; the higher one depends on the commits' digits.  Hide them, so that a name,
;; as in "guix build hurdkit-virtio", always means the pinned package.
(define (hidden-properties p)
  (alist-cons 'hidden? #t (package-properties p)))

(define-public gnumach-hurdkit-smp/open-requests
  (let ((ver (git-version "1.8" "2" %gnumach-open-requests-commit)))
    (package
      (inherit gnumach-hurdkit-smp)
      (properties (hidden-properties gnumach-hurdkit-smp))
      (version ver)
      (source
       (origin
         (inherit (package-source gnumach-hurdkit-smp))
         (uri (git-reference
               (url (string-append %fork-url-base "gnumach.git"))
               (commit %gnumach-open-requests-commit)))
         (file-name (git-file-name "gnumach-hurdkit-smp" ver))
         (sha256 (base32 %gnumach-open-requests-hash)))))))

;; The branch stands on Hurdkit's present one, which has these of upstream's
;; fixes already.
(define %glibc-fixes-in-branch
  '("glibc-upstream-realloc-mmap-copy.patch"
    "glibc-upstream-regexec-regs-double-free.patch"
    "glibc-upstream-x86-64-tanh-aliases.patch"))

;; glibc arrives by a graft (with-open-requests) so what was linked against the
;; pinned library keeps its store path, including gcc-hurdkit-cross and GHC.  A
;; graft does not reach code linked statically, so the Hurd's boot servers and
;; the virtio drivers use a cross gcc of this glibc.  glibc itself builds on the
;; pinned Hurd and GNU Mach headers inherited from glibc-hurdkit-cross.
(define-public glibc-hurdkit-cross/open-requests
  (package
    (inherit glibc-hurdkit-cross)
    (properties (hidden-properties glibc-hurdkit-cross))
    (source
     (origin
       (inherit (package-source glibc-hurdkit-cross))
       (uri (git-reference
             (url (string-append %fork-url-base "glibc.git"))
             (commit %glibc-open-requests-commit)))
       (file-name (git-file-name "glibc-hurdkit" "2.44"))
       (sha256 (base32 %glibc-open-requests-hash))
       (patches
        (append (origin-patches (package-source glibc-hurdkit))
                (glibc-upstream-fixes-patches
                 #:except %glibc-fixes-in-branch)))))
    (replacement #f)))

(define gcc-hurdkit-cross/open-requests
  (package
    (inherit (cross-gcc "x86_64-pc-gnu"
                        #:xbinutils (cross-binutils "x86_64-pc-gnu")
                        #:libc glibc-hurdkit-cross/open-requests))
    (name "gcc-hurdkit-cross")))

;; Built on the toolchain's pinned Hurd and Mach headers and glibc, so the
;; patches of hurd-hurdkit for goonix's older ones stay left out.  The Hurd
;; makes its stubs for Hurdkit's own kernel calls itself.  Their list comes
;; from the GNU Mach of the branch, as the pinned headers do not have it yet.
;; Hurdkit's present branch, on which this one stands, has all the fixes that
;; (hurdkit packages upstream-fixes) brings to the pinned Hurd.  It links two
;; drivers into rumpnet which our rump libraries do not have yet.
(define-public hurd-hurdkit/open-requests
  (let ((ver (git-version "0.9" "2" %hurd-open-requests-commit)))
    (hurdkit-built-with
     (package
       (inherit hurd-hurdkit)
       (name "hurd-hurdkit-hk-libc")
       (properties (hidden-properties hurd-hurdkit))
       (version ver)
       (source
        (origin
          (inherit (package-source hurd-hurdkit))
          (uri (git-reference
                (url (string-append %fork-url-base "hurd.git"))
                (commit %hurd-open-requests-commit)))
          (file-name (git-file-name "hurd-hurdkit" ver))
          (sha256 (base32 %hurd-open-requests-hash))
          (patches
           (append
            (remove %older-toolchain-patch?
                    (origin-patches (package-source hurd-hurdkit)))
            (list (local-file
                   (hurdkit-patch "hurd-rumpnet-drivers.patch")))))))
       (arguments
        (substitute-keyword-arguments (package-arguments hurd-hurdkit)
          ((#:phases phases #~%standard-phases)
           #~(modify-phases #$phases
               (add-after 'unpack 'take-own-kernel-calls
                 (lambda _
                   (mkdir-p "include/mach")
                   (copy-file
                    #$(file-append
                       (package-source gnumach-hurdkit-smp/open-requests)
                       "/include/mach/hurdkit.defs")
                    "include/mach/hurdkit.defs"))))))))
     gcc-hurdkit-cross/open-requests
     glibc-hurdkit-cross/open-requests
     #f)))

(define-public hurdkit-virtio/open-requests
  (let ((ver (git-version "0" "1" %virtio-open-requests-commit)))
    (hurdkit-built-with
     (package
       (inherit hurdkit-virtio)
       (properties (hidden-properties hurdkit-virtio))
       (version ver)
       (source
        (origin
          (inherit (package-source hurdkit-virtio))
          (uri (git-reference
                (url (string-append %fork-url-base "virtio.git"))
                (commit %virtio-open-requests-commit)))
          (file-name (git-file-name "virtio-hurdkit" ver))
          (sha256 (base32 %virtio-open-requests-hash)))))
     gcc-hurdkit-cross/open-requests
     glibc-hurdkit-cross/open-requests
     hurd-hurdkit/open-requests)))

(define (source-hash= pkg source)
  (and (origin? (package-source pkg))
       (origin-hash (package-source pkg))
       (equal? (origin-hash (package-source pkg))
               (origin-hash source))))

;; Graft cross glibc to its open-requests replacement and map target packages
;; still naming the pinned Hurd libraries or virtio drivers to this guest's own.
(define with-open-requests
  (let* ((grafted (package
                    (inherit (hurdkit-mark-built glibc-hurdkit-cross))
                    (replacement glibc-hurdkit-cross/open-requests)))
         (open-glibc-src (package-source glibc-hurdkit-cross/open-requests))
         (hurd-ver (package-version hurd-hurdkit/open-requests))
         (virtio-ver (package-version hurdkit-virtio/open-requests))
         (mapper
          (package-mapping
           (lambda (p)
             (let ((n (package-name p)))
               (cond
                 ((and (string=? n "glibc-hurdkit-cross")
                       (origin? (package-source p))
                       (not (source-hash= p open-glibc-src)))
                  (hurdkit-mark-built grafted))
                 ((and (string=? n "hurd-hurdkit-hk-libc")
                       (not (equal? (package-version p) hurd-ver)))
                  hurd-hurdkit/open-requests)
                 ((and (string=? n "hurdkit-virtio")
                       (not (equal? (package-version p) virtio-ver)))
                  hurdkit-virtio/open-requests)
                 (else (hurdkit-mark-built p)))))
           #:deep? #t)))
    (lambda (obj)
      (if (package? obj) (mapper obj) obj))))
