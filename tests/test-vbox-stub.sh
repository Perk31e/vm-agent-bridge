#!/usr/bin/env bash
# Drives backends/virtualbox/vbox-guest.sh with a fake VBoxManage and a fake secret-tool.
# No VM and no real credential is used. Requires: bash, jq.
# The fake's exit codes and messages are assumptions: this test shows which path the wrapper
# takes, not how a real VBoxManage behaves.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$here/../backends/virtualbox/vbox-guest.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/cfg" "$T/creds"

cat > "$T/bin/VBoxManage" <<'S'
#!/usr/bin/env bash
if [ "$1" = showvminfo ]; then
  [ "$STUB_MODE" = locked ] && { echo "VBoxManage: error: An unexpected process (PID=0x1) has tried to lock the machine, while only the process started by LaunchVMProcess (PID=0x2) is allowed" >&2; exit 1; }
  # busy: always refused. busy1: refused once, then answered.
  if [ "$STUB_MODE" = busy ] || { [ "$STUB_MODE" = busy1 ] && [ ! -e "$STUB_LOG.once" ]; }; then
    # Half of the output and then an error, as seen with the real one.
    : > "$STUB_LOG.once"; echo 'VMState="poweroff"'; echo "VBoxManage: error: The object is not ready" >&2; exit 1
  fi
  [ "$STUB_MODE" = missing ] && { echo "VBoxManage: error: Could not find a registered machine" >&2; exit 1; }
  if [ "$STUB_MODE" = off ]; then echo 'VMState="poweroff"'; elif [ "$STUB_MODE" = starting ]; then echo 'VMState="starting"'; elif [ "$STUB_MODE" = gap ]; then echo 'VMState="poweroff"'; echo 'SessionName="GUI/Qt"'; else echo 'VMState="running"'; fi
  echo 'GuestAdditionsRunLevel=2'; exit 0
fi
if [ "$1 $3" = "controlvm reboot" ]; then [ "${STUB_CONTROLVM:-ok}" = ok ] || { echo "stub: unknown controlvm command" >&2; exit 2; }; echo "controlvm reboot" >> "$STUB_LOG"; exit 0; fi
[ "$1" = guestcontrol ] || { echo "stub: unsupported $1" >&2; exit 1; }
sub="$3"; shift 3
pw=UNSET
while :; do case "${1:-}" in --username) shift 2;; --passwordfile) if [ "$2" = stdin ]; then pw="$(cat)"; pwf=stdin; else pw="$(cat "$2")"; pwf=file; fi; shift 2;; *) break;; esac; done
if [ "$pw" = UNSET ]; then p=none; elif [ -z "$pw" ]; then p=EMPTY; else p=set; fi
echo "$sub pw=$p from=${pwf:-none} args=$*" >> "$STUB_LOG"
[ -z "${STUB_ERR:-}" ] || { echo "VBoxManage: error: $STUB_ERR" >&2; exit 1; }
[ "$sub" != closesession ] || exit 0
echo "$$" > "$STUB_LOG.pid"
[ "${STUB_MODE:-}" = hang ] && exec sleep 5
[ "${STUB_MODE:-}" = stubborn ] && { trap '' TERM; exec sleep 8; }
[ "$pw" = dummy ] || { echo 'VBoxManage: error: The specified user was not able to logon on guest' >&2; exit 1; }
case "$sub" in
  mkdir) [ "$1" = --parents ] && shift; mkdir -p "$1" ;;
  copyto|copyfrom)   # as 7.2.24: --target-directory is the name of the new file
    case "$3" in *.log) [ "$sub" = copyfrom ] || [ "${STUB_LOGCOPY:-}" != fail ] || { echo 'VBoxManage: error: stub refuses to copy the log' >&2; exit 1; } ;; esac
    [ ! -d "$2" ] || { echo "VBoxManage: error: Destination \"$2\" on the guest already exists and is a directory" >&2; exit 1; }
    cp "$3" "$2" ;;
  run|start)
    exe=""
    while [ $# -gt 0 ]; do case "$1" in --exe) exe="$2"; shift 2;; --wait-stdout|--wait-stderr) shift;; --) shift; break;; *) break;; esac; done
    # As 7.2.24 does: without --exe the first word is the program, with it every word is an argument.
    [ -n "$exe" ] || { exe="$1"; shift; }
    [ "${STUB_RUN:-}" = silent ] && exit 1
    [ "${STUB_RUN:-}" = starting ] && { echo 'VBoxManage: error: Error starting guest session (current status is: starting)' >&2; exit 1; }
    [ "${STUB_RUN:-}" = fail ] && { echo 'VBoxManage: error: stub refuses to start the program' >&2; exit 1; }
    case "$exe" in
      *whoami.exe) [ $# = 0 ] || { echo "ERROR: Invalid argument/option - '$1'." >&2; exit 33; }; echo 'pc\labuser'; exit 0 ;;
      *tasklist.exe)
        [ "$*" = '/fo csv /nh /fi IMAGENAME eq explorer.exe' ] || { echo "stub: unexpected tasklist arguments: $*" >&2; exit 1; }
        [ "${STUB_TASKLIST:-}" = fail ] && { echo 'VBoxManage: error: stub refuses tasklist' >&2; exit 1; }
        [ "${STUB_TASKLIST:-}" = hang ] && exec sleep 5
        cat "$STUB_TASKLIST"; exit 0 ;;
    esac
    # start returns at once; run returns the exit code plus 32, or 126 (gctlRunCalculateExitCode).
    if [ "$sub" = start ]; then "$exe" "$@" >/dev/null 2>&1 & exit 0; fi
    r=0; "$exe" "$@" || r=$?
    if [ $r = 0 ]; then exit 0; elif [ $r -gt 93 ]; then exit 126; else exit $((r + 32)); fi ;;
  *) echo "stub: $sub $*" ;;
esac
S
cat > "$T/bin/secret-tool" <<'S'
#!/bin/sh
case "${STUB_SECRET:-ok}" in missing) exit 1 ;; empty) exit 0 ;; wrong) printf wrong ;; *) printf dummy ;; esac
S
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH" VBOXMANAGE="$T/bin/VBoxManage" STUB_LOG="$T/log" STUB_MODE=on
export VM_AGENT_BRIDGE_CONFIG="$T/cfg/config.json"
g="$T/guest"
jq -n --arg wd "$g" --arg cd "$T/creds" \
  '{backend:"virtualbox",vm:"stub-vm",guestOS:"linux",guestWorkDir:$wd,credDir:$cd,profiles:{user:{username:"labuser",store:"secret-tool",ref:"user"}}}' > "$VM_AGENT_BRIDGE_CONFIG"

fails=0; out=""; rc=0
call() { : > "$STUB_LOG"; rc=0; out="$(timeout 60 "$@" 2>&1)" || rc=$?; }
ok()   { echo "PASS: $1"; }
bad()  { echo "FAIL: $1"; printf '%s\n' "$out" | sed 's/^/      /'; echo "      VBoxManage calls: $(tr '\n' ';' < "$STUB_LOG")"; fails=$((fails+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1 (exit $rc)"; fi; }
no_login() { [ ! -s "$STUB_LOG" ]; }
no_pwfile_left() { [ -z "$(ls -A "$T/creds")" ]; }

call "$w" status; check "status: 0 with the guest user name" '[ $rc = 0 ] && grep -q "^Auth (user) : OK (" <<<"$out"'
check "the password goes through stdin, not a file" 'grep -q "from=stdin" "$STUB_LOG" && ! grep -q "from=file" "$STUB_LOG" && no_pwfile_left'
check "status: no Session line and one guest call for a Linux guest" '! grep -q "^Session" <<<"$out" && [ "$(grep -c . "$STUB_LOG")" = 1 ]'
# ---- Session line (Windows guest). The tasklist rows have the form that tasklist /fo csv prints
# on Windows 11; that VBoxManage hands the filter over as one argument is an assumption.
linux_cfg="$(cat "$VM_AGENT_BRIDGE_CONFIG")"
jq '.guestOS="windows"' <<<"$linux_cfg" > "$VM_AGENT_BRIDGE_CONFIG"
export STUB_TASKLIST="$T/tasklist"
printf '%s\r\n' '"explorer.exe","5012","Console","1","123,456 K"' '"Explorer.EXE","6100","RDP-Tcp#0","2","99,000 K"' > "$STUB_TASKLIST"
call "$w" status
check "Session: the sessions of explorer.exe" '[ $rc = 0 ] && grep -qx "Session   : explorer.exe runs in session Console (#1), RDP-Tcp#0 (#2)" <<<"$out"'
printf '%s\r\n' 'INFO: No tasks are running which match the specified criteria.' > "$STUB_TASKLIST"
call "$w" status; check "Session: none when tasklist lists no explorer.exe" '[ $rc = 0 ] && grep -q "^Session   : none " <<<"$out"'
STUB_RUN=silent call "$w" run 'C:\w\a.PS1'; check "run: a .ps1 goes to powershell.exe" 'grep -qF "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\w\a.PS1" "$STUB_LOG"'
STUB_RUN=silent call "$w" run 'C:\w\a.cmd'; check "run: a .cmd goes to cmd.exe" 'grep -qF "cmd.exe /c C:\w\a.cmd" "$STUB_LOG"'
STUB_TASKLIST=fail call "$w" status; check "Session: unknown when tasklist fails, status still 0" '[ $rc = 0 ] && grep -q "^Session   : unknown (tasklist in the guest failed" <<<"$out"'
VM_AGENT_BRIDGE_STATUS_TIMEOUT=1 STUB_TASKLIST=hang call "$w" status
check "Session: unknown when tasklist does not answer in time, status still 0" '[ $rc = 0 ] && grep -q "^Session   : unknown (tasklist in the guest did not answer" <<<"$out"'
STUB_SECRET=wrong call "$w" status; check "Session: not asked for when the login fails" '[ $rc = 11 ] && [ "$(grep -c . "$STUB_LOG")" = 1 ] && ! grep -q "^Session" <<<"$out"'
unset STUB_TASKLIST; printf '%s\n' "$linux_cfg" > "$VM_AGENT_BRIDGE_CONFIG"

STUB_MODE=off call "$w" status;     check "status: 10 when the VM is off" '[ $rc = 10 ] && no_login'
STUB_MODE=starting call "$w" status; check "status: 13 while the VM is starting" '[ $rc = 13 ] && no_login'
STUB_MODE=gap call "$w" status; check "status: 13 for poweroff with a SessionName (the start has begun)" '[ $rc = 13 ] && no_login'
call "$w" reboot; check "reboot: through the Guest Additions, no login" '[ $rc = 0 ] && grep -qx "controlvm reboot" "$STUB_LOG" && ! grep -q pw= "$STUB_LOG"'
STUB_CONTROLVM=no STUB_SECRET=wrong call "$w" reboot; check "reboot: an older VBoxManage uses a login, 11 when it is refused" '[ $rc = 11 ]'
STUB_MODE=off call "$w" reboot; check "reboot: 10 when the VM is off" '[ $rc = 10 ] && no_login'
rm -f "$T"/*.once
STUB_MODE=busy1 call "$w" status; check "status: a lock held by another call is waited for" '[ $rc = 0 ]'
STUB_MODE=busy call "$w" status; check "status: 13 when the lock stays" '[ $rc = 13 ] && no_login'
STUB_MODE=busy call "$w" run /tmp/x.sh; check "run: 13, not 10, when the lock stays" '[ $rc = 13 ] && no_login'
STUB_MODE=missing call "$w" run /tmp/x.sh; check "run: 1, not 10, for an unknown VM" '[ $rc = 1 ] && no_login'
# A fake timeout that reports the limit at once; the real one would take 30 s here.
mkdir -p "$T/tbin"; printf '#!/bin/sh\ncase "$*" in *showvminfo*) exit 124 ;; esac\nexec %s "$@"\n' "$(command -v timeout || command -v gtimeout || echo env)" > "$T/tbin/timeout"; chmod +x "$T/tbin/timeout"
for v in status "run $g/x.sh"; do
  # shellcheck disable=SC2086
  PATH="$T/tbin:$PATH" call "$w" $v; check "${v%% *}: 13 without a login when showvminfo does not answer" '[ $rc = 13 ] && no_login && grep -q "did not answer within 30 s" <<<"$out"'
done
STUB_MODE=locked call "$w" status; check "status: 13 while showvminfo is refused during a start" '[ $rc = 13 ] && no_login'
STUB_MODE=missing call "$w" status; check "status: 1 and the message for an unknown VM" '[ $rc = 1 ] && no_login && grep -q "registered machine" <<<"$out"'
STUB_SECRET=wrong call "$w" status; check "status: 11 for a wrong password" '[ $rc = 11 ]'
# Texts from the VirtualBox 7.1 source.
for e in 'The guest execution service is not ready (yet)' 'The guest execution service is not available' \
         'Guest Additions are not installed or not ready (yet)' 'The guest did not respond within time'; do
  STUB_ERR="$e" call "$w" status; check "status: 13 for \"$e\"" '[ $rc = 13 ]'
done
VM_AGENT_BRIDGE_STATUS_TIMEOUT=1 STUB_MODE=hang call "$w" status
check "status: 13 when the guest does not answer within the limit" '[ $rc = 13 ] && grep -q UNREACHABLE <<<"$out"'
s=$SECONDS; VM_AGENT_BRIDGE_STATUS_TIMEOUT=1 STUB_MODE=stubborn call "$w" status
check "status: 13 when the probe also ignores SIGTERM" '[ $rc = 13 ] && [ $((SECONDS-s)) -lt 6 ]'
check "status: the session of the ended VBoxManage is closed, by its process id and without a login" \
  'grep -qxF "closesession pw=none from=none args=--session-name [$(cat "$STUB_LOG.pid")] VBoxManage*" "$STUB_LOG"'
call "$w" status; check "status: no session is closed after a normal answer" '[ $rc = 0 ] && ! grep -q closesession "$STUB_LOG"'
e='Maximum number of concurrent guest sessions (32) reached'
printf 'exit 0\n' > "$T/m.sh"
for v in status "push $T/m.sh $T/m2.sh" "run $T/m.sh"; do
  # shellcheck disable=SC2086
  STUB_ERR="$e" call "$w" $v; check "${v%% *}: 1 and a hint when all guest sessions are in use" '[ $rc = 1 ] && grep -q "shut the guest down and start the VM again" <<<"$out"'
done
for l in abc 0 -5 1.5; do
  VM_AGENT_BRIDGE_STATUS_TIMEOUT="$l" call "$w" status
  check "status: a limit of \"$l\" is replaced by 45" '[ $rc = 0 ] && grep -q "using 45" <<<"$out"'
done
# timeout -s INT stands in for Ctrl-C: it signals the process group of the wrapper.
s=$SECONDS; VM_AGENT_BRIDGE_STATUS_TIMEOUT=20 STUB_MODE=hang call timeout -s INT 1 "$w" status
check "status: Ctrl-C ends the probe at once" '[ $rc != 0 ] && [ $((SECONDS-s)) -lt 4 ]'
e="The specified user account on the guest is restricted and can't be used to logon"
STUB_ERR="$e" call "$w" status; check "status: 11 for a restricted account" '[ $rc = 11 ]'
echo 'exit 0' > "$T/e.sh"; STUB_ERR="$e" call "$w" job "$T/e.sh"
check "job: a restricted account gives 11 after exactly one login" '[ $rc = 11 ] && [ "$(wc -l < "$STUB_LOG")" -eq 1 ]'

printf '#!/bin/bash\na=(1 2 3); echo "n=${#a[@]}"; exit 7\n' > "$T/a.sh"
mkdir -p "$T/dl"
for v in status "job $T/a.sh" "push $T/a.sh $g" "pull $g/a.sh $T/dl" "run $g/a.sh" "raw stat $g"; do
  # shellcheck disable=SC2086
  STUB_SECRET=missing call "$w" $v; check "unreadable secret, $v: exit 1 and no VBoxManage login" '[ $rc = 1 ] && no_login && no_pwfile_left'
  # shellcheck disable=SC2086
  STUB_SECRET=empty call "$w" $v;   check "empty secret, $v: exit 1 and no VBoxManage login" '[ $rc = 1 ] && no_login && no_pwfile_left'
done

call "$w" job "$T/a.sh"; check "job: bash script with an array returns 7" '[ $rc = 7 ] && grep -q "^n=3$" <<<"$out"'
STUB_MODE=off call "$w" job "$T/a.sh"; check "job: 10 when the VM is off" '[ $rc = 10 ] && no_login'
STUB_RUN=fail call "$w" job "$T/a.sh"
check "job: launcher never started -> exit 1, the old log is not reported" \
  '[ $rc = 1 ] && ! grep -q "^RC=7$" <<<"$out" && ! grep -q "^n=3$" <<<"$out" && grep -q "stub refuses to start" <<<"$out"'
call "$w" job "$T/a.sh"   # put a complete a.log back
STUB_LOGCOPY=fail call "$w" job "$T/a.sh"
check "job: the log cannot be replaced -> stops before running anything" \
  '[ $rc != 0 ] && [ $rc != 7 ] && ! grep -q "^run " "$STUB_LOG" && ! grep -q "^RC=7$" <<<"$out"'

for v in "job $T/a.sh" "push $T/a.sh $g"; do
  # shellcheck disable=SC2086
  STUB_SECRET=wrong call "$w" $v
  check "$v: a wrong password gives 11 after exactly one login" '[ $rc = 11 ] && [ "$(wc -l < "$STUB_LOG")" -eq 1 ] && no_pwfile_left'
done
printf 'printf no-newline\n' > "$T/nl.sh"
call "$w" job "$T/nl.sh"; check "job: output without a final newline still returns 0" '[ $rc = 0 ] && grep -q "^no-newline$" <<<"$out"'

# Ended while VBoxManage runs: no file may exist at any time, whether the signal reaches only the
# wrapper or its whole process group (Ctrl-C, timeout). setsid gives the wrapper its own group.
for v in status "job $T/a.sh" "raw stat $g"; do for how in one group; do
  : > "$STUB_LOG"; out=""; rc=0
  # shellcheck disable=SC2086
  STUB_MODE=hang setsid "$w" $v >/dev/null 2>&1 & p=$!
  for _ in $(seq 50); do [ -s "$STUB_LOG" ] && break; sleep 0.1; done
  seen="$(find "$T/creds" -name '.tmp-passwordfile.*' | wc -l)"
  if [ "$how" = one ]; then kill -TERM "$p"; else kill -TERM -- "-$p"; fi
  wait "$p" 2>/dev/null || rc=$?
  check "$v ended by SIGTERM ($how): no password file left" '[ "$seen" -eq 0 ] && [ -s "$STUB_LOG" ] && [ $rc != 0 ] && no_pwfile_left'
  kill -KILL -- "-$p" 2>/dev/null; rm -f "$T"/creds/.tmp-*
done; done
echo x > "$T/creds/.tmp-passwordfile.old"; touch -t 202001010000 "$T/creds/.tmp-passwordfile.old"
echo x > "$T/creds/.tmp-passwordfile.new"
call "$w" status
check "a password file left by SIGKILL is removed later, a recent one is not" \
  '[ ! -e "$T/creds/.tmp-passwordfile.old" ] && [ -e "$T/creds/.tmp-passwordfile.new" ]'
rm -f "$T/creds/.tmp-passwordfile.new"

head -c 100000 /dev/urandom > "$T/b"
call "$w" push "$T/b" "$g"; r1=$rc; call "$w" pull "$g/b" "$T/dl"
check "push and pull round-trip" '[ $r1 = 0 ] && [ $rc = 0 ] && cmp -s "$T/b" "$T/dl/b"'
mkdir -p "$g/my.dir"; echo 1 > "$T/n.txt"
for c in "$g/new.txt:$g/new.txt" "$g/made:$g/made/n.txt" "$g/made2/:$g/made2/n.txt" "$g/my.dir:$g/my.dir/n.txt" "$g/p/n.txt:$g/p/n.txt" "$g/p/q.txt:$g/p/q.txt"; do
  call "$w" push "$T/n.txt" "${c%%:*}"; check "push n.txt ${c%%:*}: lands as ${c#*:}" '[ $rc = 0 ] && [ -f "${c#*:}" ] && grep -q "^pushed .* -> ${c#*:}\$" <<<"$out"'
done
mkdir -p "$T/h.dir"
for c in "$T/h/new.txt:$T/h/new.txt" "$T/h/made:$T/h/made/n.txt" "$T/h.dir:$T/h.dir/n.txt" "$T/h/n.txt:$T/h/n.txt"; do
  call "$w" pull "$g/p/n.txt" "${c%%:*}"; check "pull n.txt ${c%%:*}: lands as ${c#*:}" '[ $rc = 0 ] && [ -f "${c#*:}" ]'
done
(cd "$T/h" && "$w" pull "$g/p/n.txt" rel.txt) >/dev/null 2>&1; check "pull to a relative name" '[ -f "$T/h/rel.txt" ]'
STUB_SECRET=wrong call "$w" pull "$g/b" "$T/dl"; check "pull: 11 for a refused login" '[ $rc = 11 ]'
STUB_ERR='Error starting guest session (current status is: error)' call "$w" status; check "status: 13 while the guest service comes up" '[ $rc = 13 ]'
for e in -1073741502 VERR_DUPLICATE; do STUB_ERR="Waiting for guest process failed: $e" call "$w" status; check "status: 13 while the guest shuts down ($e)" '[ $rc = 13 ]'; done
for v in "push $T/b $g" "pull $g/b $T/dl" "run $g/r.sh" "job $T/nl.sh"; do for e in 'Error starting guest session (current status is: starting)' 'Waiting for guest process failed: VERR_DUPLICATE'; do
  # shellcheck disable=SC2086
  STUB_ERR="$e" call "$w" $v; check "${v%% *}: 13 after one call, with the message ($e)" '[ $rc = 13 ] && grep -qF "$e" <<<"$out" && [ "$(wc -l < "$STUB_LOG")" -eq 1 ]'
done; done
STUB_RUN=starting call "$w" job "$T/nl.sh"; check "job: 13 when only the start of the script meets a guest that is not ready" '[ $rc = 13 ]'
STUB_RUN=silent call "$w" status; check "status: 13 when VBoxManage fails without a word" '[ $rc = 13 ]'
STUB_ERR='something else' call "$w" status; check "status: 1, not 11, for any other error" '[ $rc = 1 ]'
STUB_MODE=off call "$w" push "$T/b" "$g"; check "push: 10 when the VM is off" '[ $rc = 10 ] && no_login'
printf 'exit 4\n' > "$g/r.sh"; call "$w" run "$g/r.sh"; check "run: returns the exit code (4)" '[ $rc = 4 ]'
STUB_SECRET=wrong call "$w" run "$g/r.sh"; check "run: 11 after one refused login, with the message" '[ $rc = 11 ] && grep -q "not able to logon" <<<"$out" && [ "$(wc -l < "$STUB_LOG")" -eq 1 ]'
STUB_SECRET=wrong call "$w" run "$g/r.sh" --no-wait; check "run --no-wait: 11 for a refused login" '[ $rc = 11 ]'
printf 'echo out; echo "not able to logon" >&2; exit 1\n' > "$g/r.sh"; o="$("$w" run "$g/r.sh" 2>"$T/err")"; r1=$?
check "run: both streams arrive, and a guest script's own 1 stays 1" '[ $r1 = 1 ] && [ "$o" = out ] && [ "$(cat "$T/err")" = "not able to logon" ]'

printf 'exit 200\n' > "$g/r.sh"; call "$w" run "$g/r.sh"; check "run: 126 and a hint for a code above 93" '[ $rc = 126 ] && grep -q "above 93" <<<"$out"'
printf 'sleep 1; echo x > "%s/nw"\n' "$g" > "$g/nw.sh"; call "$w" run "$g/nw.sh" --no-wait; r1=$rc; early=no; [ ! -e "$g/nw" ] || early=yes; sleep 2
check "run --no-wait: returns before the script ends" '[ $r1 = 0 ] && [ $early = no ] && [ -f "$g/nw" ]'

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "All checks passed."
