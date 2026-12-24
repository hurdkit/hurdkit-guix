# Sourced by the Haskell daemon checks, once GUIX_OS is set.
#
# A guest declared with operating-system-on-hurdkit has its root disk on
# virtio-blk and its network card on virtio-net: boot it that way.
guest_on_virtio=0
if grep -q '(operating-system-on-hurdkit' "$GUIX_OS"; then
    guest_on_virtio=1
    export GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio
fi

# check_guest_devices: for such a guest, fail unless the booted guest really
# runs on virtio.  The kernel's list of boot modules, on the serial console,
# names the disk's driver; the root file system names the disk it is on; pfinet
# and /dev/vnet0 name the network card and its driver; and the processes show
# that neither rumpdisk nor netdde runs beside them.  Needs GUIX_DIR, the
# guix_vm function and a started guest.
check_guest_devices() {
    ((guest_on_virtio)) || return 0
    local log facts modules running name wrong=()
    if ! log="$(cat "$GUIX_DIR/.serial-current")" || [[ ! -r "$log" ]]; then
        echo "FAIL: there is no serial log of this boot"
        return 1
    fi
    facts="$(guix_vm ssh root 'export PATH=/run/current-system/profile/bin:$PATH
        echo "ROOT $(fsysopts / 2>&1)"
        echo "NET $(fsysopts /servers/socket/2 2>&1)"
        echo "VNET0 $(showtrans /dev/vnet0 2>&1)"
        ps -eo pid,args')" || {
        echo "FAIL: cannot ask the guest about its devices"
        return 1
    }
    # GNU Mach prints "task loaded: NAME ARGUMENTS" for every boot module.
    modules="$(tr -d '\r' < "$log" |
        sed -n 's/^task loaded: \([^ ]*\).*/\1/p' | sed 's,.*/,,; s/\.static$//')"
    # The program of each process without its directory, as a field of the
    # line: 'ps' begins every column with a space, the first one too.
    running="$(awk '$1 ~ /^[0-9]+$/ { n = split($2, part, "/")
                                      sub(/\.static$/, "", part[n])
                                      print part[n] }' <<<"$facts")"

    grep -qx virtio-blk <<<"$modules" || wrong+=("the kernel loaded no virtio-blk at boot")
    grep -qx rumpdisk <<<"$modules" && wrong+=("the kernel loaded rumpdisk at boot")
    grep -q '^ROOT .*:device:wd0' <<<"$facts" || wrong+=("the root file system is not on wd0")
    grep -q '^NET .*vnet0' <<<"$facts" || wrong+=("pfinet is not on vnet0")
    grep -Eq '^VNET0 .*/virtio-net( |$)' <<<"$facts" || wrong+=("/dev/vnet0 is not virtio-net's")
    for name in virtio-blk virtio-net; do
        grep -qx "$name" <<<"$running" || wrong+=("the guest runs no $name")
    done
    for name in rumpdisk netdde; do
        grep -qx "$name" <<<"$running" && wrong+=("the guest runs $name")
    done

    if ((${#wrong[@]})); then
        printf 'FAIL: %s\n' "${wrong[@]}"
        echo "boot modules: ${modules//$'\n'/ }"
        echo "the guest's devices and processes:"
        sed 's/^/    /' <<<"$facts"
        return 1
    fi
    echo "PASS: the guest runs on virtio-blk and virtio-net"
}
