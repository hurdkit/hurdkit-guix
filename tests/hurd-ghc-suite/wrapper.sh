#!/usr/bin/env bash
# Target wrapper: wrapper.sh PROG [ARGS...] | --shell COMMAND
# Runs a test program in a fresh extract on the guest over SSH (peon user,
# $HOME). Stages the directory only when GHC_SUITE_STAGE_ONLY=1 is set.
set -uo pipefail
prog=${1:?usage: wrapper.sh PROG [ARGS...] | --shell COMMAND}
shift
shellcmd=
if [ "$prog" = --shell ]; then
    shellcmd=${1:?--shell needs COMMAND}
    shift
fi
port=${GHC_SUITE_GUEST_PORT:?GHC_SUITE_GUEST_PORT is not set}
key=${GHC_SUITE_GUEST_KEY:?GHC_SUITE_GUEST_KEY is not set}
user=${GHC_SUITE_GUEST_USER:-peon}
host=${GHC_SUITE_GUEST_HOST:-127.0.0.1}
gtimeout=${GHC_SUITE_GUEST_TIMEOUT:-320}
gloc=${GHC_SUITE_GUEST_LOCALE_DIR:-/run/current-system/locale}
errlog=${GHC_SUITE_WRAPPER_LOG:-${TMPDIR:-/tmp}/ghc-suite-wrapper-errors.log}

SSHOPTS=(-F /dev/null -q -i "$key" -o IdentitiesOnly=yes -o IdentityAgent=none
         -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
         -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=10
         -o ServerAliveInterval=15 -o ServerAliveCountMax=4
         -p "$port" "$user@$host")
S() { ssh "${SSHOPTS[@]}" "$@"; }
Sn() { ssh -n "${SSHOPTS[@]}" "$@"; }
say() {
    printf 'ghc-suite wrapper: %s\n' "$*" >&2
    printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" >> "$errlog" 2>/dev/null || true
}
# Call a guest gone only after three failed probes, 10 s apart.
dead() {
    local why="$1" i
    say "first failure ($why); probing three times"
    for i in 1 2 3; do
        if Sn true </dev/null >/dev/null 2>&1; then
            say "guest still answers on probe $i after: $why"
            return 1
        fi
        say "probe $i failed (after $why)"
        [ "$i" -lt 3 ] && sleep 10
    done
    [ -n "${GHC_SUITE_GUEST_FAILMARK:-}" ] && printf '%s\n' "$why" > "$GHC_SUITE_GUEST_FAILMARK" 2>/dev/null || true
    say "guest unreachable ($why); marking failed"
    exit 97
}

arc=$(mktemp "${TMPDIR:-/tmp}/ghc-suite-arc.XXXXXX") || exit 97
art=$(mktemp "${TMPDIR:-/tmp}/ghc-suite-art.XXXXXX") || exit 97
trap 'rm -f "$arc" "$art"' EXIT
tar -C . -chf - . 2>/dev/null | gzip -1 -n > "$arc" || exit 97
sha=$(sha256sum "$arc" | cut -d' ' -f1)

# Three kinds of standard input: nothing (/dev/null), a file, or a stream
# (kept open a while after the host's stream ended, as in a pipe).
if [ /dev/stdin -ef /dev/null ]; then
    take='in=/dev/null' feed='' stdin_redir='<"$in"'
elif [ -f /dev/stdin ]; then
    take='cat > "$in" || exit 97' feed='' stdin_redir='<"$in"'
else
    take='' feed='( cat 2>/dev/null; sleep 3 ) |' stdin_redir=''
fi

if [ -n "$shellcmd" ]; then
    q="$shellcmd"
else
    case "$prog" in ./*) rprog=$prog ;; *) rprog=./$prog ;; esac
    q=$(printf '%q' "$rprog")
    for a in "$@"; do q="$q $(printf '%q' "$a")"; done
fi
esc=$(printf '%s' "$q" | sed "s/'/'\\\\''/g")
label=$(printf '%q' "${PWD##*/}: $prog $*")

read -r -d '' run_script <<REMOTE || true
set -u
base="\$HOME"
a="\$base/ghc-suite-cache/$sha.tar.gz"
[ -f "\$a" ] || exit 95
r=\$(mktemp -d "\$base/ghct.XXXXXX") || exit 97
trap 'rm -rf "\$r" 2>/dev/null' EXIT
in="\$r/.stdin"; ef="\$r/.stderr"
export in ef
for l in $gloc/*/en_US.utf8; do
    [ ! -d "\$l" ] || export GUIX_LOCPATH=$gloc LOCPATH="\${l%/en_US.utf8}" LC_CTYPE=en_US.utf8 LANG=en_US.utf8
done
$take
tar -C "\$r" -m -xzf "\$a" --warning=no-timestamp >/dev/null 2>&1 || exit 97
ulimit -c 0 2>/dev/null || true
cd "\$r" || exit 97
# Run timeout in a subshell that exits normally with its status ('; exit \$?' prevents
# bash's exec optimisation from letting the subshell die by signal itself, which would
# make the outer shell print its own "Segmentation fault" line into stderr). The
# subshell's stderr goes to a file inside the session so timeout/shell diagnostics
# about a signal death can be filtered while the program's own stderr (and fd-swap
# pipelines such as grep_stderr) pass through to ssh stderr unchanged.
$feed ( timeout --kill-after=8 $gtimeout sh -c '$esc' $stdin_redir; exit \$? ) 2>"\$ef"
rc=\$?
if [ "\$rc" -gt 128 ]; then
    died="(Segmentation fault|Floating point exception|Aborted|Bus error|Illegal instruction)"
    grep -v -E "the monitored command dumped core|^[^:]*: line [0-9]+: +[0-9]+ \$died|^\$died( \(core dumped\))?\$" "\$ef" >&2 || true
else
    cat "\$ef" >&2
fi
sess() { f=\$(cat "/proc/\$1/stat" 2>/dev/null) || return 1; f=\${f##*) }; set -- \$f; echo "\${4:-}"; }
[ "\$(sess \$\$)" = "\$\$" ] && {
    n=0
    while [ "\$n" -lt 20 ]; do
        left=""
        for s in /proc/[0-9]*; do
            p=\${s#/proc/}
            [ "\$p" = "\$\$" ] && continue
            l=\$(cat "\$s/stat" 2>/dev/null) || continue
            st=\${l##*) }; set -- \$st
            [ "\${4:-}" = "\$\$" ] && [ "\${1:-}" != Z ] && left="\$left \$p"
        done
        [ -z "\$left" ] && break
        sleep 0.1; n=\$((n + 1))
    done
    if [ -n "\$left" ]; then
        printf '%s\t%s\n' $label "\$left" >> "\$base/ghc-suite-left.log"
        kill -9 \$left 2>/dev/null || true
        rc=96
    fi
}
mkdir -p "\$base/ghc-suite-prof/$sha" 2>/dev/null
for f in ./*.hp ./*.prof ./*.stat ./*.stats; do
    [ -f "\$f" ] && cp -f "\$f" "\$base/ghc-suite-prof/$sha/" 2>/dev/null || true
done
exit \$rc
REMOTE

probe_rc=0
Sn "test -f \$HOME/ghc-suite-cache/$sha.tar.gz" </dev/null || probe_rc=$?
case "$probe_rc" in
    0) ;;
    1|95)
        urc=0
        # Keep only a small bounded cache on the guest's root filesystem:
        # test archives average a few MB each and thousands of distinct
        # test directories would otherwise fill the guest root disk.
        S "d=\$HOME/ghc-suite-cache; mkdir -p \"\$d\" && t=\"\$d/$sha.tar.gz.new.\$\$\" && cat > \"\$t\" && mv -f \"\$t\" \"\$d/$sha.tar.gz\" && (ls -t \"\$d\"/*.tar.gz 2>/dev/null | tail -n +13 | xargs -r rm -f)" < "$arc" || urc=$?
        if [ "$urc" != 0 ]; then
            dead "upload failed (rc $urc)" || { say "upload failed while guest answers (rc $urc)"; exit 97; }
        fi
        ;;
    *) dead "cache probe exited $probe_rc" || exit 97 ;;
esac
[ -n "${GHC_SUITE_STAGE_ONLY:-}" ] && exit 0

rc=0
S "$run_script" || rc=$?
if [ "$rc" = 95 ]; then
    # 95 means the archive vanished between probe and run: re-upload once.
    if ! Sn "test -f \$HOME/ghc-suite-cache/$sha.tar.gz" </dev/null >/dev/null 2>&1; then
        urc=0
        S "d=\$HOME/ghc-suite-cache; mkdir -p \"\$d\" && t=\"\$d/$sha.tar.gz.re.\$\$\" && cat > \"\$t\" && mv -f \"\$t\" \"\$d/$sha.tar.gz\"" < "$arc" || urc=$?
        if [ "$urc" = 0 ]; then
            rc=0
            S "$run_script" || rc=$?
        fi
    fi
fi
if [ "$rc" = 255 ]; then
    dead "ssh connection lost during the run" || true
fi
case "$*" in
    *" -p "*|*" -h"*|*" -h "*)
        if Sn "cd \$HOME/ghc-suite-prof/$sha 2>/dev/null && tar -cf - . 2>/dev/null" </dev/null > "$art" 2>/dev/null; then
            [ -s "$art" ] && tar -m -xf "$art" 2>/dev/null || true
        fi
        Sn "rm -rf \$HOME/ghc-suite-prof/$sha" </dev/null >/dev/null 2>&1 || true
        ;;
esac
exit "$rc"
