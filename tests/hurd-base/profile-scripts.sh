#!/usr/bin/env bash
# Run in the guest. Start each interpreter on empty input so that even
# commands with side effects can be checked without running their bodies.
export LC_ALL=C
profile=/run/current-system/profile
shopt -s nullglob globstar
count=0
failed=0
for file in "$profile"/{bin,sbin,libexec}/**/*; do
    [[ -f "$file" && -x "$file" ]] || continue
    {
        IFS= read -r -N 2 magic
        [[ "$magic" == '#!' ]] || continue
        read -r interpreter arg _
    } < "$file" || { echo "Cannot read $file"; failed=1; continue; }
    ((count++))
    if [[ "${interpreter##*/}" == env && -n "$arg" ]]; then
        interpreter=$arg
    fi
    if ! "$interpreter" </dev/null >/dev/null; then
        echo "Cannot run $interpreter for $file"
        failed=1
    fi
done
echo "Checked $count profile scripts"
((count > 0 && failed == 0))
