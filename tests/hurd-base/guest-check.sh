# Run as root in a guest on the base: one libc, and its locales.
set -u
status=0
fail() { echo "FAIL: $*"; status=1; }
pass() { echo "PASS: $*"; }
sys=/run/current-system/profile/bin

# One libc in the store, so in the guest's closure.
libcs=$(ls -d /gnu/store/*/lib/libc.so.0.3 2>/dev/null)
if [ "$(printf '%s\n' "$libcs" | grep -c .)" != 1 ]; then
    fail "libc.so.0.3 found in: $(echo $libcs)"
    exit 1
fi
lib=${libcs%/libc.so.0.3}
ld=$(ls "$lib"/ld*.so* | head -n 1)
pass "one libc in the store: $lib"

# The lines of "ld.so --list" about libc itself.  Other libraries' names end
# the same way, libshouldbeinlibc's for one.
libc_lines() { awk '$1 == "libc.so.0.3" || $1 ~ /\/libc\.so\.0\.3$/'; }

# The programs name no other libc: the interpreter and RUNPATH are store
# references in the file, and ld.so resolves the rest.  procfs's maps names
# no files on the Hurd.
# The daemon may start on the first connection, so ask what only it can
# answer: listing the roots reads them without connecting.
$sys/guix gc --references /run/current-system > /dev/null 2>&1 ||
    fail 'the daemon does not answer'
daemon=$(ps -eo args= | awk '$1 ~ /\/bin\/guix-daemon$/ && $1 ~ /haskell/ {print $1; exit}')
probe=$(readlink -f $sys/HurdProbe)
[ -n "$daemon" ] || fail "no Haskell daemon process: $(ps -eo args= | grep guix-daemon)"
for program in $daemon $probe; do
    [ -x "$program" ] || { fail "no program $program"; continue; }
    other=
    for dir in $(grep -aoE '/gnu/store/[0-9a-z]{32}-[^/:]+/lib' "$program" | sort -u); do
        [ -e "$dir/libc.so.0.3" ] && [ "$dir" != "$lib" ] && other="$other $dir"
    done
    # "ld.so --list PROGRAM" is killed, without a message, on the Haskell
    # daemon, a large program linked at a fixed address.  The loader lists it
    # when the program is started as usual, so ask that way.  Only for a program
    # which names this loader: any other would run.
    if grep -aqF "$lib/ld" "$program"; then
        listed=$(LD_TRACE_LOADED_OBJECTS=1 "$program" 2>&1)
        rc=$?
        resolved=$(printf '%s\n' "$listed" | libc_lines)
        case $resolved in
            *"=> $lib/libc.so.0.3"*) ;;
            *) other="$other (status $rc: ${resolved:-$listed})" ;;
        esac
    else
        other="$other (interpreter not in $lib)"
    fi
    if [ -z "$other" ]; then
        pass "$program uses the libc in the store"
    else
        fail "$program uses another libc:$other"
    fi
done
checked=0
for program in $(ps -eo args= | awk '$1 ~ /^\// {print $1}' | sort -u); do
    [ "$(head -c 4 "$program" 2>/dev/null)" = "$(printf '\177ELF')" ] || continue
    # The daemon was listed above.
    [ "$program" != "$daemon" ] || continue
    listed=$("$ld" --list "$program" 2>&1)
    rc=$?
    if [ "$rc" -ge 128 ]; then
        fail "$program: the loader was killed listing it (status $rc) $listed"
        continue
    fi
    # A statically linked program has nothing to list.
    [ "$rc" = 0 ] || continue
    checked=$((checked + 1))
    bad=$(printf '%s\n' "$listed" | libc_lines | grep -vF "=> $lib/libc.so.0.3")
    [ -z "$bad" ] || fail "$program loads $bad"
done
[ "$checked" -gt 0 ] && pass "$checked running programs resolve that libc only" ||
    fail "no running program was listed"

# halt and reboot are the Shepherd's, which stops the services first.  The
# Hurd's ask the startup server at once.
for name in halt reboot; do
    target=$(readlink -f "$(command -v $name)")
    case $target in
        /gnu/store/*-shepherd-*/sbin/$name) pass "$name is the Shepherd's" ;;
        *) fail "$name is $target, not the Shepherd's" ;;
    esac
done

# Locales: compiled for this libc, found by default and through GUIX_LOCPATH.
version=$("$lib/../bin/locale" --version | sed -n '1s/.* //p')
listed=$(unset LOCPATH GUIX_LOCPATH; "$lib/../bin/locale" -a)
echo "locale -a: $(echo $listed)"
case " $(echo $listed) " in
    *" fr_FR.utf8 "*) pass "locale -a lists fr_FR.utf8" ;;
    *) fail "locale -a lists no fr_FR.utf8" ;;
esac
month=$(unset LOCPATH GUIX_LOCPATH; LC_ALL=fr_FR.utf8 $sys/date -u -d @0 +%B)
[ "$month" = janvier ] && pass "date in fr_FR.utf8: $month" ||
    fail "date in fr_FR.utf8: $month"
rm -rf /tmp/base-locales
mkdir -p "/tmp/base-locales/$version"
ln -s "/run/current-system/locale/$version/fr_FR.utf8" "/tmp/base-locales/$version/xx_XX.utf8"
month=$(unset LOCPATH; GUIX_LOCPATH=/tmp/base-locales LC_ALL=xx_XX.utf8 $sys/date -u -d @0 +%B)
[ "$month" = janvier ] && pass "GUIX_LOCPATH is honoured (libc $version)" ||
    fail "GUIX_LOCPATH is ignored (libc $version): $month"
rm -rf /tmp/base-locales
# C.UTF-8, which programs ask for by name without any setting here.
case " $(echo $listed) " in
    *" C.UTF-8 "* | *" C.utf8 "*) pass "locale -a lists C.UTF-8" ;;
    *) fail "locale -a lists no C.UTF-8" ;;
esac
guile=/run/current-system/profile/bin/guile
(unset LOCPATH GUIX_LOCPATH
 LC_ALL=C.UTF-8 $guile --no-auto-compile -c '(setlocale LC_ALL "")') &&
    pass "setlocale with LC_ALL=C.UTF-8" || fail "setlocale with LC_ALL=C.UTF-8"
said=$(unset LOCPATH GUIX_LOCPATH; LC_ALL=C.UTF-8 $sys/guix --version 2>&1 >/dev/null)
case $said in
    "") pass "guix says nothing under LC_ALL=C.UTF-8" ;;
    *) fail "guix under LC_ALL=C.UTF-8: $said" ;;
esac
exit "$status"
