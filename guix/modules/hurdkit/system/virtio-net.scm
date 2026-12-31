;;; Guest-side support for using Hurdkit's virtio-net instead of netdde.
(define-module (hurdkit system virtio-net)
  #:use-module (gnu)
  #:use-module (gnu packages hurd)
  #:use-module (gnu services base)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (hurdkit packages virtio)
  #:export (hurd-virtio-net-operating-system))

(define static-networking-provision
  (@@ (gnu services base) static-networking-provision))

(define %virtio-net-qemu-static-networking
  ;; QEMU's user-mode stack, on the device node backed by virtio-net.
  (static-networking
   (inherit %qemu-static-networking)
   (addresses (list (network-address
                     (device "vnet0")
                     (value "10.0.2.15/24"))))))

(define (virtio-net-activation hurd virtio)
  ;; This is passive on purpose.  The pfinet networking activation opens
  ;; /dev/vnet0 and thereby starts virtio-net; no Shepherd service ordering
  ;; or separately started driver is needed.
  #~(begin
      (use-modules (guix build utils))
      (mkdir-p "/dev")
      (invoke #$(file-append hurd "/bin/settrans")
              "--create" "/dev/vnet0"
              #$(file-append virtio "/bin/virtio-net") "--serve")))

(define (virtio-net-service svc)
  ;; operating-system-with-hurd changes the kind of the static networking
  ;; service so that pfinet comes from the selected Hurd.  Preserve the kind
  ;; and all its service extensions; modify only the interface record.
  (service (service-kind svc)
           (map (lambda (network)
                  (if (memq 'networking
                            (static-networking-provision network))
                      %virtio-net-qemu-static-networking
                      network))
                (service-value svc))))

(define* (hurd-virtio-net-operating-system os #:key (hurd hurd) (virtio hurdkit-virtio))
  "Return OS using virtio-net as its only NIC and no netdde package.
The HURD package supplies settrans and pfinet."
  (operating-system
   (inherit os)
   (packages (cons virtio
                   (filter (lambda (package)
                             (not (string-prefix? "netdde"
                                                  (package-name package))))
                           (operating-system-packages os))))
   (services
    (cons (simple-service 'hurdkit-virtio-net activation-service-type
                          (virtio-net-activation hurd virtio))
          (map (lambda (svc)
                 (if (memq (service-type-name (service-kind svc))
                           '(static-networking hurd-static-networking))
                     (virtio-net-service svc)
                     svc))
               (operating-system-user-services os))))))
