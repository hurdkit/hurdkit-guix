#!/usr/bin/env bash
# Given the service command, its resolved path and the expected revision,
# print the binary to probe. For the wrapper, read the running daemon's
# NUL-separated command line. The launcher passes HS as argv[0] on exec.
daemon_binary() {
    local service=$1 binary=$2 rev=$3
    [[ $rev =~ ^[0-9a-f]{7}$ ]] || return 1
    case "$service" in
        /gnu/store/*-goonix-with-haskell-daemon-direct-*-goonix."$rev"/bin/guix-daemon) ;;
        /gnu/store/*-goonix-with-haskell-daemon-*-goonix."$rev"/bin/guix-daemon)
            IFS= read -r -d '' binary || return 1 ;;
        *) return 1 ;;
    esac
    [[ $binary == /gnu/store/*-goonix-hurd-haskell-daemon-*-goonix."$rev"/bin/guix-daemon ]] || return 1
    printf '%s\n' "$binary"
}
