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
(define %gnumach-open-requests-commit "7ba811b2e00c2eaa4f21364b79f7f618e64b51ca")
(define %gnumach-open-requests-hash
  "1n7qx5g39g1906hbdf5cwg5aiywvdk5xi8qfxmylaqxnbsf9glgz")

(define %hurd-open-requests-commit "1a88f5d6a3c4753ac04ebc52dfc19fec9f091542")
(define %hurd-open-requests-hash
  "17m5ycscasngd6h9rqkxlrya1dl88p89zi2c1nql2g78y24qdhzn")

(define %glibc-open-requests-commit "583132370d37544bef720eedac4080e50c10cdb7")
(define %glibc-open-requests-hash
  "0675nm992vapb9yxxb5zwcr92cbwnnzzy6ggr0m2m17zygw4f81p")

(define %virtio-open-requests-commit "585c266657e1416f21e60aa9b0b5dd30ab97f915")
(define %virtio-open-requests-hash
  "1hcvbyzl8jrnl8ygy4wsspqh75zdg35pginxcbi3ymv1s1ap05jb")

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
