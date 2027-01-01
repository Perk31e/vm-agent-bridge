#!/usr/bin/env bash
# The numbers in the TODO headings of both READMEs must match the checkboxes below them.
set -u
cd "$(dirname "$0")/.." || exit 1
fails=0
check() {  # check <file> <heading start> <heading with the two numbers as %s> <summary with one %s>
  local part done open
  part="$(awk -v h="$2" 'index($0, "## ") == 1 { on = index($0, h) == 1 } on' "$1")"
  done="$(grep -c '^- \[x\]' <<<"$part")"; open="$(grep -c '^- \[ \]' <<<"$part")"
  # shellcheck disable=SC2059
  for want in "$(printf "$3" "$done" "$((done + open))")" "$(printf "$4" "$done")"; do
    if grep -qF -- "$want" <<<"$part"; then echo "PASS: $1: $want"
    else echo "FAIL: $1: expected \"$want\""; fails=$((fails + 1)); fi
  done
}
check README.md '## TODO' '(%s of %s resolved)' 'Resolved (%s)'
check README.ko.md '## TODO' '(%s/%s ' ' (%s)</b></summary>'
[ "$fails" = 0 ] || exit 1
echo "All checks passed."
