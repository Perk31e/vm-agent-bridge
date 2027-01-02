#!/usr/bin/env bash
# Drives backends/utm/utm-guest.sh with a fake utmctl that runs the "guest" commands on this
# machine. No VM is used. Requires: bash, jq. Exit codes and behaviour of the fake follow what was
# measured with UTM 5.0.9 on a Korean macOS: 1 for every error of utmctl, with a translated text.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$here/../backends/utm/utm-guest.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/cfg" "$T/guest"
cat > "$T/bin/utmctl" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
fail() { printf 'Error from event: 작업을 완료할 수 없습니다.(OSStatus 오류 -2700.)\n%s\n' "$1" >&2; exit 1; }
down() { [ -f "$STUB_DIR/down" ]; }
agent() {
  [ "$STUB_MODE" = started ] || fail 'The virtual machine is not running.'
  if down || [ "${STUB_AGENT:-up}" = missing ]; then fail 'The QEMU guest agent is not running or not installed on the guest.'; fi
}
v="$1"; shift
case "$v" in file|usb|snapshot) v="$v $1"; shift ;; esac
case "$v" in list) echo 'UUID Status Name'; exit 0 ;; version) echo 5.0.9; exit 0 ;; esac
[ "$1" = "the vm" ] || { echo 'Error: Virtual machine not found.' >&2; exit 1; }
shift
case "$v" in
  status) [ "$STUB_MODE" != hang ] || exec sleep 20; echo "$STUB_MODE" ;;
  exec)
    agent; [ "$1" = --cmd ] || exit 64; shift
    case "$*" in *'systemctl reboot'*) [ "${STUB_REBOOT:-ok}" = ok ] || exit 1; touch "$STUB_DIR/down"; exit 0 ;; esac
    case "$*" in *lost*) fail 'Guest agent: PID ld does not exist' ;; esac
    command -v "$1" >/dev/null || fail 'Failed to execute child process'
    out="$("$@" 2>"$STUB_DIR/e"; echo "x$?")"; printf '%s' "${out%x*}"; cat "$STUB_DIR/e" >&2; rc="${out##*x}"
    [ ! -f "$STUB_DIR/die" ] || { touch "$STUB_DIR/down"; fail 'port is not connected'; }
    exit "$rc" ;;
  'file push') agent; [ -d "$(dirname "$1")" ] || fail 'No such file or directory'; umask 0; cat > "$1" ;;
  'file pull') agent; [ -f "$1" ] || fail 'No such file or directory'; cat "$1" ;;
  *) echo "stub: $v $*" ;;
esac
S
chmod +x "$T/bin/utmctl"
export UTMCTL="$T/bin/utmctl" STUB_LOG="$T/log" STUB_DIR="$T" STUB_MODE=started VM_AGENT_BRIDGE_CONFIG="$T/cfg/config.json"
jq -n --arg wd "$T/guest/work" '{backend:"utm",vm:"the vm",guestOS:"linux",guestWorkDir:$wd,profiles:{}}' > "$VM_AGENT_BRIDGE_CONFIG"
fails=0 rc=0 out=""
call() { : > "$STUB_LOG"; rc=0; out="$("$@" 2>&1 </dev/null)" || rc=$?; }
check() { if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1 (exit $rc)"; printf '%s\n' "$out" | sed 's/^/      /'; fails=$((fails + 1)); fi; }

call "$w" status; check "status: 0" '[ $rc = 0 ] && grep -q "Agent     : responding" <<<"$out"'
for m in stopped paused; do
  STUB_MODE=$m call "$w" status; check "status, VM $m: 10" '[ $rc = 10 ]'
  STUB_MODE=$m call "$w" run "$T/x.sh"; check "run, VM $m: 10 and no guest call" '[ $rc = 10 ] && ! grep -q "^exec" "$STUB_LOG"'
done
STUB_AGENT=missing call "$w" status; check "status, agent does not answer: 13" '[ $rc = 13 ]'
STUB_MODE=hang VM_AGENT_BRIDGE_STATUS_TIMEOUT=1 call "$w" status; check "status, UTM does not answer: 13 after the limit" '[ $rc = 13 ]'
jq '.vm="other"' "$VM_AGENT_BRIDGE_CONFIG" > "$T/cfg/other.json"
VM_AGENT_BRIDGE_CONFIG="$T/cfg/other.json" call "$w" status; check "unknown VM: 1, not 10" '[ $rc = 1 ] && grep -q "not found" <<<"$out"'

printf 'echo out; echo err >&2; exit "$(cat %s/code)"\n' "$T" > "$T/x.sh"
for c in 0 1 7; do echo $c > "$T/code"; call "$w" run "$T/x.sh"; check "run: exit code $c and both outputs" '[ $rc = '$c' ] && grep -q "^out$" <<<"$out" && grep -q "^err$" <<<"$out"'; done
STUB_AGENT=missing call "$w" run "$T/x.sh"; check "run, agent does not answer: 13" '[ $rc = 13 ]'
echo : > "$T/lost.sh"; call "$w" run "$T/lost.sh"; check "run, agent restarted meanwhile: 13" '[ $rc = 13 ] && grep -q "result is lost" <<<"$out"'
echo "sleep 4; echo done > $T/late" > "$T/slow.sh"
s=$SECONDS; call "$w" run "$T/slow.sh" --no-wait; check "run --no-wait: returns before the program ends" '[ $rc = 0 ] && [ $((SECONDS-s)) -lt 4 ] && [ ! -e "$T/late" ]'
n=0; while [ ! -e "$T/late" ] && [ $n -lt 10 ]; do sleep 1; n=$((n+1)); done; check "run --no-wait: the program runs on" '[ -e "$T/late" ]'
STUB_AGENT=missing call "$w" run "$T/slow.sh" --no-wait; check "run --no-wait, agent does not answer: 13" '[ $rc = 13 ]'

head -c 100000 /dev/urandom > "$T/a b 한.bin"
call "$w" push "$T/a b 한.bin" "$T/guest/"; check "push into a folder: same content" '[ $rc = 0 ] && cmp -s "$T/a b 한.bin" "$T/guest/a b 한.bin"'
check "push: a new guest file is not writable for everybody" 'ls -l "$T/guest/a b 한.bin" | grep -q "^-rw-r--r--"'
chmod 600 "$T/guest/a b 한.bin"; call "$w" push "$T/a b 한.bin" "$T/guest/"; check "push: an existing guest file keeps its mode" 'ls -l "$T/guest/a b 한.bin" | grep -q "^-rw-------"'
call "$w" push "$T/none" "$T/guest/n"; check "push, no such host file: 1 and no guest file" '[ $rc = 1 ] && [ ! -e "$T/guest/n" ]'
call "$w" push "$T/x.sh" "$T/no/dir/x"; check "push, no such guest folder: 1" '[ $rc = 1 ] && ! grep -q "^pushed" <<<"$out"'
call "$w" pull "$T/guest/a b 한.bin" "$T/back"; check "pull: same content" '[ $rc = 0 ] && cmp -s "$T/a b 한.bin" "$T/back"'
call "$w" pull "$T/guest/none" "$T/back"; check "pull, no such guest file: 1 and the host file is untouched" '[ $rc = 1 ] && cmp -s "$T/a b 한.bin" "$T/back"'

printf '#!/bin/bash\necho hello\nexit 7' > "$T/j.sh"
call "$w" job "$T/j.sh"; check "job: exit code 7 and the log" '[ $rc = 7 ] && grep -q "^hello$" <<<"$out"'
STUB_AGENT=missing call "$w" job "$T/j.sh"; check "job, agent does not answer: 13" '[ $rc = 13 ]'
printf 'touch %s/die; echo half\n' "$T" > "$T/k.sh"
call "$w" job "$T/k.sh"; check "job, the guest goes down meanwhile: 13" '[ $rc = 13 ]'; rm -f "$T/die" "$T/down"

call "$w" reboot; check "reboot: 0 once the agent is gone" '[ $rc = 0 ] && grep -q "the guest is down" <<<"$out"'; rm -f "$T/down"
STUB_REBOOT=refused call "$w" reboot; check "reboot refused: 1" '[ $rc = 1 ]'

call "$w" raw start; check "raw start: the VM is put in" 'grep -qx "start the vm" "$STUB_LOG"'
call "$w" raw stop --request; check "raw stop --request: passed on without a warning" 'grep -qx "stop the vm --request" "$STUB_LOG" && ! grep -q WARN <<<"$out"'
call "$w" raw stop; check "raw stop: warns that it cuts the power" 'grep -q "WARN.*--request" <<<"$out"'
call "$w" raw snapshot create --name s1; check "raw with a verb of two words" 'grep -qx "snapshot create the vm --name s1" "$STUB_LOG"'
call "$w" raw list; check "raw list: no VM" 'grep -qx list "$STUB_LOG"'
call "$w" raw exec --cmd /bin/echo --profile x; check "raw: options that look like ours reach utmctl" '[ $rc = 0 ] && grep -q -- "--profile x" <<<"$out"'

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "All checks passed."
