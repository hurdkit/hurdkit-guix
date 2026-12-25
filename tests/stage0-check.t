#!/usr/bin/env bash
# TAP test of the stage 0 gate with the guest replaced by stubs: the gate reads
# the guest's screenshot from the guest's directory, GUIX_DIR.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
command -v tclsh >/dev/null 2>&1 || { echo '1..0 # SKIP tclsh is required'; exit 0; }
mkdir "$TEST_DIR/bin" "$TEST_DIR/guest"
cat > "$TEST_DIR/bin/guix" <<'SH'
#!/usr/bin/env bash
echo 'guix (goonix) stub'
SH
# Only the screenshot leaves something behind: a black 640x400 screen.
cat > "$TEST_DIR/bin/make" <<'SH'
#!/usr/bin/env bash
[[ "$1" == guix-screenshot ]] || exit 0
printf 'P6\n640 400\n255\n' > "$GUIX_DIR/screen.ppm"
head -c $((640 * 400 * 3)) /dev/zero >> "$GUIX_DIR/screen.ppm"
SH
chmod +x "$TEST_DIR/bin/"*
PATH="$TEST_DIR/bin:$PATH" GUIX_DIR="$TEST_DIR/guest" STAGE0_GPUS='' \
    STAGE0_ARTIFACT_DIR="$TEST_DIR/artifacts" \
    bash "$REPO_ROOT/scripts/stage0_check.sh" > "$TEST_DIR/output" 2>&1
rc=$?
echo '1..1'
if (( rc == 0 )) && grep -q 'PASS: Hurd boots with the default GPU setting (640x400)' "$TEST_DIR/output"; then
    echo 'ok 1 - stage 0 reads the screenshot from GUIX_DIR'
else
    echo 'not ok 1 - stage 0 reads the screenshot from GUIX_DIR'
    sed 's/^/# /' "$TEST_DIR/output"
    exit 1
fi
