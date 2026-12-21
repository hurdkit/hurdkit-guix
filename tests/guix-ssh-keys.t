#!/usr/bin/env bash
# TAP: the SSH keys of this repository's guests are RSA only. None of our
# keys is elliptic-curve, so no guest declaration, flake or script may make
# or read an Ed25519 or ECDSA SSH key, and sshd must not be configured with
# one. What is allowed: a third-party key (the archive signing keys that
# goonix ships, or the host's signing key), the archive key kind note, the
# cleanup of old host key files, and this test itself.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

mapfile -t files < <(
    find guix scripts tests -type f ! -name guix-ssh-keys.t 2>/dev/null
    ls flake.scm Makefile 2>/dev/null)

number=0
failures=0
check() {
    local description="$1" found="$2"
    number=$((number + 1))
    if [[ -z "$found" ]]; then
        echo "ok $number - $description"
    else
        echo "not ok $number - $description"
        sed 's/^/# /' <<<"$found"
        failures=$((failures + 1))
    fi
}

# An SSH key of an account: a file name or a command line. Ed25519 and
# ECDSA must not appear in that form; the host key type lines and the
# deletion of the old host key files are not an account key.
# Exceptions, each a use the rule allows, never a blanket skip of a file:
#   - guix-release.t's `item=' line is the release gate's own grep, not a
#     key it reads;
#   - guix-release.t's ccc-root_ed25519.pub fixture is a REFUSAL case: the
#     test asserts that check_no_builder_keys rejects a closure carrying
#     that name. It exists to be rejected, so naming it here is the point.
accounts="$(grep -n -E '(^|[^A-Za-z0-9_])[A-Za-z0-9_\{\$]*_(ed25519|ecdsa)(\.pub)?\b' "${files[@]}" |
    grep -v 'guix-release\.t:[0-9]*: *item=' |
    grep -v 'guix-release\.t:[0-9]*:.*ccc-root_ed25519\.pub' || true)"
check 'no declaration, flake, script or test names an Ed25519 or ECDSA SSH key file' "$accounts"

# Generating one. ssh-keygen -t must be rsa here, not an elliptic curve.
# The vault identity of goonix-flake.t is not a guest SSH key: goonix's
# `guix secrets' reads and writes Ed25519 identities only, and that is the
# vault, not the SSH login of a guest.
keygen="$(grep -n -E 'ssh-keygen[^|&]*-t +(ed25519|ecdsa)' "${files[@]}" |
    grep -v 'goonix-flake\.t:.*-f "\$identity"' || true)"
check 'no script generates an Ed25519 or ECDSA SSH key' "$keygen"

# sshd offers an RSA host key only: every openssh-configuration that turns
# the default generation off says which algorithms it offers, and no one
# writes an elliptic-curve host key type into an sshd configuration.
hostkeys="$(grep -n -E 'HostKey[^ ]* .*(ecdsa|ed25519)|HostKeyAlgorithms[^"\\]*(ecdsa|ed25519)' \
    guix/*.scm scripts/*.sh 2>/dev/null || true)"
check 'no sshd configuration offers an Ed25519 or ECDSA host key' "$hostkeys"

# The public key options of the flake: the required-key name is the file
# the declaration would read; an Ed25519 one there is the old scheme.
flake="$(grep -n -E 'required-key "[a-z]+_(ed25519|ecdsa)"' flake.scm 2>/dev/null || true)"
check 'the flake requires no Ed25519 or ECDSA account key' "$flake"

# The account key generation in guix_vm.sh is RSA-4096, not a default.
generation="$(grep -n -E 'ssh-keygen -q -t rsa -b 4096' scripts/guix_vm.sh || true)"
if [[ -n "$generation" ]]; then
    echo "ok $((number + 1)) - the account keys are generated as RSA-4096"
else
    echo "not ok $((number + 1)) - the account keys are generated as RSA-4096"
    failures=$((failures + 1))
fi
number=$((number + 1))

echo "1..$number"
exit "$failures"
