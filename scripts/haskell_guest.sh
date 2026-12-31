# Sourced by the Haskell daemon checks, once GUIX_OS is set.
#
# A guest declared with operating-system-on-hurdkit has its root disk on
# virtio-blk and its network card on virtio-net: boot it that way.
guest_on_virtio=0
if grep -q '(operating-system-on-hurdkit' "$GUIX_OS"; then
    guest_on_virtio=1
    export GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio
fi

# Record shutdown in the same verdict as the guest checks. An EXIT trap
# may call this again after the explicit stop before reporting the verdict.
stop_guest() {
    local -n verdict=${1:-status}
    if ((started)); then
        started=0
        if ! guix_vm stop; then
            echo "FAIL: the guest did not shut down cleanly" >&2
            verdict=1
        fi
    fi
}

# check_guest_devices: for such a guest, fail unless the booted guest really
# runs on virtio.  The disk's driver says on the serial console which it is:
# virtio-blk takes rumpdisk.static's place in the system's Hurd and runs under
# the name "rumpdisk", so neither the boot modules nor the processes tell the
# two apart.  Two processors which write to the console at once mix their
# lines, so any one line of the driver may be broken: every line of it counts.
# The root file system names the disk it is on; pfinet and
# /dev/vnet0 name the network card and its driver; and the processes show one
# disk server and no netdde.  Needs GUIX_DIR, the guix_vm function and a
# started guest.
check_guest_devices() {
    ((guest_on_virtio)) || return 0
    local log facts console modules running servers wrong=()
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
    console="$(tr -d '\r\0' < "$log")"
    # GNU Mach prints "task loaded: NAME ARGUMENTS" for every boot module.
    modules="$(sed -n 's/^task loaded: \([^ ]*\).*/\1/p' <<<"$console" |
        sed 's,.*/,,; s/\.static$//')"
    # The program of each process without its directory, as a field of the
    # line: 'ps' begins every column with a space, the first one too.
    running="$(awk '$1 ~ /^[0-9]+$/ { n = split($2, part, "/")
                                      sub(/\.static$/, "", part[n])
                                      print part[n] }' <<<"$facts")"

    grep -q 'virtio-blk: ' <<<"$console" ||
        wrong+=("the disk's driver is not virtio-blk")
    grep -q 'rumpdisk: Initializing Rump block device layer' <<<"$console" &&
        wrong+=("the real rumpdisk started")
    grep -q '^ROOT .*:device:wd0' <<<"$facts" || wrong+=("the root file system is not on wd0")
    grep -q '^NET .*vnet0' <<<"$facts" || wrong+=("pfinet is not on vnet0")
    grep -Eq '^VNET0 .*/virtio-net( |$)' <<<"$facts" || wrong+=("/dev/vnet0 is not virtio-net's")
    grep -qx virtio-net <<<"$running" || wrong+=("the guest runs no virtio-net")
    servers="$(grep -cx rumpdisk <<<"$running")"
    ((servers == 1)) || wrong+=("processes named rumpdisk: $servers, not one")
    grep -qx netdde <<<"$running" && wrong+=("the guest runs netdde")

    if ((${#wrong[@]})); then
        printf 'FAIL: %s\n' "${wrong[@]}"
        echo "boot modules: ${modules//$'\n'/ }"
        grep -e 'virtio-blk: ' -e 'rumpdisk: Initializing' <<<"$console" |
            sed 's/^/console: /'
        echo "the guest's devices and processes:"
        sed 's/^/    /' <<<"$facts"
        return 1
    fi
    echo "PASS: the guest runs on virtio-blk and virtio-net"
}
