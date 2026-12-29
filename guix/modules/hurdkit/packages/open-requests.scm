;;; The GNU Mach, Hurd, glibc and virtio drivers of branch open-requests of our
;;; forks, for operating-system-on-hurdkit with #:guest 'open-requests.
(define-module (hurdkit packages open-requests)
  #:use-module (gnu packages cross-base)
  #:use-module (guix git-download)
  #:use-module (guix packages)
  #:use-module (hurdkit packages hurd)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit packages upstream-fixes)
  #:use-module (hurdkit packages virtio)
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
(define %gnumach-open-requests-commit "9bc91a5f84b3b8a90b68c83c90eaeb2d0ee80fdd")
(define %gnumach-open-requests-hash
  "1d4b7wfvl3dc72vb9p4x7qyvmbb6cdbryzc0klrmfkzz4lcqqykw")

(define %hurd-open-requests-commit "977cf97ebfa88dedc83619e22644918f5cc4bb89")
(define %hurd-open-requests-hash
  "00c51fryncqngbhk782abhc5368s8ba8hyhr6jdck00vbz65n8cr")

(define %glibc-open-requests-commit "fa0de063646ff144f6fac5b5a904eca1b20b5fac")
(define %glibc-open-requests-hash
  "1mh98b66a4h3vw203rmc7m34d5wcpkjx8z2lbj4gyy4k5r9smqkx")

(define %virtio-open-requests-commit "841fbf891fae7ff0f4c60b5fe6fa3e6c683e36e6")
(define %virtio-open-requests-hash
  "0m78swrlfka3l55ad8v6varlf07js2l494k0bwyizj4c68kj70gr")

(define %fork-url-base "https://github.com/77787777778777/")

(define (%older-headers-patch? patch)
  (member (basename patch)
          '("hurd-bpf-opcodes.patch"
            "hurd-task-max-priority.patch"
            "hurd-vm-page-read-if-present.patch")))

(define-public gnumach-hurdkit-smp/open-requests
  (let ((ver (git-version "1.8" "2" %gnumach-open-requests-commit)))
    (package
      (inherit gnumach-hurdkit-smp)
      (version ver)
      (source
       (origin
         (inherit (package-source gnumach-hurdkit-smp))
         (uri (git-reference
               (url (string-append %fork-url-base "gnumach.git"))
               (commit %gnumach-open-requests-commit)))
         (file-name (git-file-name "gnumach-hurdkit-smp" ver))
         (sha256 (base32 %gnumach-open-requests-hash)))))))

;; glibc arrives by a graft (with-open-requests) so what was linked against the
;; pinned library keeps its store path, including gcc-hurdkit-cross and GHC.  A
;; graft does not reach code linked statically, so the Hurd's boot servers and
;; the virtio drivers use a cross gcc of this glibc.  glibc itself builds on the
;; pinned Hurd and GNU Mach headers inherited from glibc-hurdkit-cross.
(define-public glibc-hurdkit-cross/open-requests
  (package
    (inherit glibc-hurdkit-cross)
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
                (glibc-upstream-fixes-patches)))))
    (replacement #f)))

(define gcc-hurdkit-cross/open-requests
  (package
    (inherit (cross-gcc "x86_64-pc-gnu"
                        #:xbinutils (cross-binutils "x86_64-pc-gnu")
                        #:libc glibc-hurdkit-cross/open-requests))
    (name "gcc-hurdkit-cross")))

;; Built on the toolchain's pinned Hurd and Mach headers, so the three patches
;; of hurd-hurdkit for goonix's older Mach headers stay left out.
(define-public hurd-hurdkit/open-requests
  (let ((ver (git-version "0.9" "2" %hurd-open-requests-commit)))
    (hurdkit-built-with
     (package
       (inherit hurd-hurdkit)
       (name "hurd-hurdkit-hk-libc")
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
            (remove %older-headers-patch?
                    (origin-patches (package-source hurd-hurdkit)))
            (hurd-upstream-fixes-patches))))))
     gcc-hurdkit-cross/open-requests
     glibc-hurdkit-cross/open-requests
     #f)))

(define-public hurdkit-virtio/open-requests
  (let ((ver (git-version "0" "1" %virtio-open-requests-commit)))
    (hurdkit-built-with
     (package
       (inherit hurdkit-virtio)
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
