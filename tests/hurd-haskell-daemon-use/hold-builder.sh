#!/usr/bin/env bash
# shellcheck disable=SC2154 # $out is set by the daemon for every builder
# Builder of the restart part's derivation: bash -e hold-builder.sh GATE
# NONCE SLEEP.  It begins its output at once and then does what it is told,
# one file GATE/do-NONCE-PID-STEP at a time, so that the gate can run two
# builders of the same derivation and choose who writes when:
#   finish    complete the output and end
#   append    add to the output as it is now, and go on
#   rewrite   replace the output, and end
# For append and rewrite, GATE/did-NONCE-PID-STEP says whether the system
# let it write.  The builder outlives the daemon which reads its errors: the
# shell's message for a refused write would end it with SIGPIPE before it has
# answered, so that message is dropped.  GATE/starts-NONCE-PID holds the builder's user id.
gate=$1; nonce=$2; slp=$3
me=$nonce-$$
printf 'held-' > "$out"
echo "${GATE_FAKE_UID:-$UID}" > "$gate/starts-$me"
waited=0
step=1
while :; do
  while [ ! -s "$gate/do-$me-$step" ]; do
    waited=$((waited + 1))
    if [ "$waited" -gt 900 ]; then
      echo 'the builder was never told what to do' >&2
      exit 3
    fi
    "$slp" 1
  done
  read -r what < "$gate/do-$me-$step"
  if [ "$what" = finish ]; then
    printf '%s\n' "$nonce" >> "$out"
    exit 0
  elif [ "$what" = append ]; then
    if echo stale 2>/dev/null >> "$out"; then did=wrote; else did=refused; fi
    echo "$did" > "$gate/did-$me-$step"
  else
    if echo stale 2>/dev/null > "$out"; then did=wrote; else did=refused; fi
    echo "$did" > "$gate/did-$me-$step"
    exit 0
  fi
  step=$((step + 1))
done
