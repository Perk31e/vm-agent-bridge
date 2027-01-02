#!/usr/bin/env bash
# Drives backends/vmware/vmrun-guest.sh with a fake vmrun and a fake secret-tool.
# No VM and no real credential is used. Requires: bash, jq.
# The fake writes the "[AppLoader]" note to stderr and its errors to stdout, as vmrun does on
# a Linux host. Its exit codes and messages for guest operations are assumptions: this test
# shows which path the wrapper takes, not how a real vmrun behaves.
# First version written on the Ubuntu test host (2027-01-01); checks added here.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$here/../backends/vmware/vmrun-guest.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/cfg"

cat > "$T/bin/vmrun" <<'S'
#!/usr/bin/env bash
echo '[AppLoader] Use shipped Linux kernel AIO access library.' >&2
echo 'An up-to-date "libaio" or "libaio1" package from your system is preferred.' >&2
gp=UNSET vp=UNSET
while :; do case "${1:-}" in -T) shift 2;; -gu) shift 2;; -gp) gp="$2"; shift 2;; -vp) vp="$2"; shift 2;; *) break;; esac; done
c="$1"; vm="${2:-}"; shift; [ $# -gt 0 ] && shift
if [ "$gp" = UNSET ]; then p=none; elif [ -z "$gp" ]; then p=EMPTY; else p=set; fi
if [ "$vp" = UNSET ]; then v=none; elif [ -z "$vp" ]; then v=EMPTY; else v=set; fi
echo "$c pw=$p vp=$v args=$*" >> "$STUB_LOG"
# STUB_REMEMBERED: VMware opens the image without a password and refuses a wrong one.
[ -z "${STUB_REMEMBERED:-}" ] || [ "$vp" = UNSET ] || { echo 'Error: Incorrect password'; exit 255; }
# STUB_VP: the image is encrypted with this password. "list" does not open the image.
if [ -n "${STUB_VP:-}" ] && [ "$c" != list ]; then
  [ "$vp" != UNSET ] || { echo 'Error: A password is required for this operation'; exit 255; }
  [ "$vp" = "$STUB_VP" ] || { echo 'Error: Incorrect password'; exit 255; }
fi
if [ "$c" != list ] && [ "$c" != checkToolsState ] && [ "$STUB_MODE" = tools_down ]; then
  echo 'Error: The VMware Tools are not running in the virtual machine'; exit 255; fi
# The second text vmrun has for the same state, seen live from a copy to a slow guest.
if [ "$c" != list ] && [ "$c" != checkToolsState ] && [ "$STUB_MODE" = tools_down_guest ]; then
  echo 'Error: VMware Tools are not running in the guest'; exit 255; fi
if [ "$gp" != UNSET ] && [ "$gp" != dummy ]; then echo 'Error: Invalid user name or password for the guest OS'; exit 255; fi
case "$c" in
  list) if [ "$STUB_MODE" = off ]; then echo 'Total running VMs: 0'; else echo 'Total running VMs: 1'; echo "$STUB_VM"; fi ;;
  checkToolsState) echo running ;;
  listProcessesInGuest)
    [ "$STUB_MODE" = hang ] && exec sleep 5
    [ "$STUB_MODE" = stubborn ] && { trap '' TERM; exec sleep 8; }
    if [ -n "${STUB_PROCS:-}" ]; then printf '%s\r\n' 'Process list: 3'; cat "$STUB_PROCS"
    else echo 'Process list: 2'; echo 'pid=1, owner=root, cmd=init'; fi ;;
  directoryExistsInGuest) if [ -d "$1" ]; then echo 'The directory exists.'; else echo 'The directory does not exist.'; fi ;;
  createDirectoryInGuest) mkdir -p "$1" ;;
  copyFileFromHostToGuest)
    case "$2" in *.log) [ "${STUB_LOGCOPY:-}" = fail ] && { echo 'Error: stub refuses to copy the log'; exit 255; } ;; esac
    cp "$1" "$2" ;;
  copyFileFromGuestToHost) cp "$1" "$2" ;;
  runProgramInGuest)
    # VMware Tools stop (and come back) while the program runs; vmrun does not return.
    [ -z "${STUB_STOP:-}" ] || { printf '%s\n' "$STUB_STOP" >> "$(dirname "$STUB_VM")/vmware.log"; exec sleep 25; }
    [ "${STUB_RUN:-}" = fail ] && { echo 'Error: stub refuses to start the program'; exit 255; }
    if [ "$1" = -noWait ]; then shift; "$@" >/dev/null 2>&1 & exit 0; fi
    "$@" >/dev/null 2>&1; r=$?
    [ $r = 0 ] || { echo "Guest program exited with non-zero exit code: $r"; exit $r; } ;;
  reset)
    [ -z "${STUB_HARD:-}" ] || printf '%s\n' 'VMAutomation_ResetImpl: SoftReboot failed.' 'VMAutomation_Reset. Trying hard reset' >> "$(dirname "$STUB_VM")/vmware.log"
    echo "reset $1" ;;
  snapshot|deleteSnapshot)
    [ -z "${STUB_VP:-}" ] || [ "$STUB_MODE" = suspended ] || { echo 'Error: Authentication for encrypted virtual machine failed'; exit 255; } ;;
  start) echo started; sleep 12 & ;;   # the window that stays open and keeps its inherited output
  *) echo "stub: $c $*" ;;
esac
S
cat > "$T/bin/secret-tool" <<'S'
#!/bin/sh
# lookup service vm-agent-bridge <attribute> <ref>
if [ "$4" = vm-encryption ]; then
  case "${STUB_VMSECRET:-ok}" in missing) exit 1 ;; empty) exit 0 ;; wrong) printf 'not the image pw' ;; *) printf 'image pw' ;; esac
  exit 0
fi
case "${STUB_SECRET:-ok}" in missing) exit 1 ;; empty) exit 0 ;; wrong) printf wrong ;; *) printf dummy ;; esac
S
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH" VMRUN="$T/bin/vmrun" STUB_LOG="$T/log" STUB_VM="$T/vm.vmx" STUB_MODE=on
export VM_AGENT_BRIDGE_CONFIG="$T/cfg/config.json"
g="$T/guest work"; : > "$STUB_VM"
jq -n --arg vm "$STUB_VM" --arg wd "$g" --arg cd "$T/cfg" \
  '{backend:"vmware",vm:$vm,guestOS:"linux",guestWorkDir:$wd,credDir:$cd,profiles:{user:{username:"labuser",store:"secret-tool",ref:"user"}}}' > "$VM_AGENT_BRIDGE_CONFIG"

fails=0; out=""; rc=0
call() { : > "$STUB_LOG"; rc=0; out="$(timeout 60 "$@" 2>&1)" || rc=$?; }   # call <command...>
ok()   { echo "PASS: $1"; }
bad()  { echo "FAIL: $1"; printf '%s\n' "$out" | sed 's/^/      /'; echo "      vmrun calls: $(tr '\n' ';' < "$STUB_LOG")"; fails=$((fails+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1 (exit $rc)"; fi; }       # check <name> <condition>
no_login() { ! grep -Eq 'pw=(EMPTY|set)' "$STUB_LOG"; }

call "$w" status
check "status: 0, and the Auth line shows vmrun's answer, not the [AppLoader] note" \
  '[ $rc = 0 ] && grep -q "^Auth (user) : OK (Process list: 2)$" <<<"$out"'
check "status: no -vp for a VM without vmEncryption in the config" '! grep -q "vp=set" "$STUB_LOG"'
STUB_MODE=off call "$w" status;        check "status: 10 when the VM is off" '[ $rc = 10 ] && no_login'
mv "$STUB_VM" "$STUB_VM.x"; STUB_MODE=off call "$w" status; mv "$STUB_VM.x" "$STUB_VM"
check "status: 1, not 10, when the .vmx does not exist" '[ $rc = 1 ] && grep -q "does not exist" <<<"$out"'
STUB_MODE=tools_down call "$w" status; check "status: 13 when VMware Tools are not running" '[ $rc = 13 ]'
STUB_SECRET=wrong call "$w" status;    check "status: 11 for a wrong password" '[ $rc = 11 ]'
VM_AGENT_BRIDGE_STATUS_TIMEOUT=2 STUB_MODE=hang call "$w" status
check "status: 13 when the guest does not answer within the limit" '[ $rc = 13 ] && grep -q UNREACHABLE <<<"$out"'
s=$SECONDS; VM_AGENT_BRIDGE_STATUS_TIMEOUT=1 STUB_MODE=stubborn call "$w" status
check "status: 13 when the probe also ignores SIGTERM" '[ $rc = 13 ] && [ $((SECONDS-s)) -lt 6 ]'
for l in abc 0 -5 1.5; do
  VM_AGENT_BRIDGE_STATUS_TIMEOUT="$l" call "$w" status
  check "status: a limit of \"$l\" is replaced by 45" '[ $rc = 0 ] && grep -q "using 45" <<<"$out"'
done
# timeout -s INT stands in for Ctrl-C: it signals the process group of the wrapper.
# A stock Mac has no timeout. The same limit then comes from perl.
mkdir "$T/nolimit"; ln -s /usr/bin/* "$T/nolimit/" 2>/dev/null; ln -s /bin/* "$T/nolimit/" 2>/dev/null
ln -sf "$(command -v jq)" "$T/nolimit/jq"; rm -f "$T/nolimit/timeout" "$T/nolimit/gtimeout" "$T/nolimit/perl"
printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v perl)" > "$T/nolimit/perl"; chmod +x "$T/nolimit/perl"
nolimit=(env PATH="$T/bin:$T/nolimit")
call "${nolimit[@]}" "$w" status; check "status without timeout: 0" '[ $rc = 0 ]'
VM_AGENT_BRIDGE_STATUS_TIMEOUT=2 STUB_MODE=hang call "${nolimit[@]}" "$w" status
check "status without timeout: 13 when the guest does not answer" '[ $rc = 13 ] && grep -q UNREACHABLE <<<"$out"'
s=$SECONDS; VM_AGENT_BRIDGE_STATUS_TIMEOUT=1 STUB_MODE=stubborn call "${nolimit[@]}" "$w" status
check "status without timeout: a probe that ignores SIGTERM is killed" '[ $rc = 13 ] && [ $((SECONDS - s)) -lt 7 ]'
# shellcheck disable=SC2016
bash -c '. "$1"; exec perl -e "$vab_perl_timeout" 30 sleep 17.25' _ "$here/../lib/common.sh" & p=$!
sleep 1; pgrep -f 'sleep 17.25' >/dev/null && started=1 || started=0
kill "$p"; wait "$p" 2>/dev/null; sleep 1
check "status without timeout: SIGTERM ends the probe too" '[ $started = 1 ] && ! pgrep -f "sleep 17.25" >/dev/null'
check "status without timeout: no timeout was found" '! env PATH="$T/bin:$T/nolimit" sh -c "command -v timeout || command -v gtimeout"'
s=$SECONDS; VM_AGENT_BRIDGE_STATUS_TIMEOUT=20 STUB_MODE=hang call timeout -s INT 1 "$w" status
check "status: Ctrl-C ends the probe at once" '[ $rc != 0 ] && [ $((SECONDS-s)) -lt 4 ]'

# VMware Tools stop while a guest program runs: vmrun never returns, the host's vmware.log tells.
log="$(dirname "$STUB_VM")/vmware.log"
up='2027-01-02T01:24:29.100Z In(05) vmx TOOLS: appName=toolbox, oldStatus=0, status=1, guestInitiated=0.'
down='2027-01-02T01:23:48.990Z In(05) vmx TOOLS: appName=toolbox, oldStatus=1, status=0, guestInitiated=1.'
dnd='2027-01-02T01:23:49.000Z In(05) vmx TOOLS: appName=toolbox-dnd, oldStatus=1, status=0, guestInitiated=1.'
printf 'echo hi\n' > "$T/h.sh"
printf '%s\n' "${down/01:23/01:03}" "$up" > "$log"
s=$SECONDS; STUB_STOP="$down
$up" call "$w" job "$T/h.sh"
check "job: 13 when Tools stopped during the run" '[ $rc = 13 ] && [ $((SECONDS-s)) -lt 20 ] && grep -q "Its log in the guest: .*h.log" <<<"$out"'
check "job: nothing about the ended process" '! grep -qi "terminated\|killed" <<<"$out"'
STUB_STOP="$dnd" call timeout 14 "$w" run "$T/h.sh"; check "run: goes on waiting after an old stop or one of toolbox-dnd" '[ $rc = 124 ]'
call "$w" run "$T/h.sh"; check "run: 0 with old stops in the log" '[ $rc = 0 ]'
rm "$log"
s=$SECONDS; STUB_STOP=x call timeout -s INT 2 "$w" run "$T/h.sh"
check "run: Ctrl-C ends the call at once" '[ $rc != 0 ] && [ $((SECONDS-s)) -lt 5 ]'
STUB_STOP=x "$w" run "$T/h.sh" >/dev/null 2>&1 & p=$!
sleep 2; kill "$p"; wait "$p" 2>/dev/null
watchers() { pgrep -f "vmrun-guest.sh run $T/h.sh" | wc -l | tr -d ' '; }
n="$(watchers)"; sleep 3
[ "$n" -gt 0 ] && [ "$(watchers)" = 0 ] && ok "run: nothing keeps watching when the wrapper was killed" || bad "run: the watcher outlived the wrapper ($n, then $(watchers))"
rm "$log"

call "$w" status; check "status: no Session line for a Linux guest" '! grep -q "^Session" <<<"$out"'
# ---- Session line (Windows guest). The process lines are written in the form of the vmrun
# manual; they were not captured from a real guest.
linux_cfg="$(cat "$VM_AGENT_BRIDGE_CONFIG")"
jq '.guestOS="windows"' <<<"$linux_cfg" > "$VM_AGENT_BRIDGE_CONFIG"
export STUB_PROCS="$T/procs"
session() { grep '^Session' <<<"$out"; }
printf '%s\r\n' 'pid=4, owner=NT AUTHORITY\SYSTEM, cmd=System' 'pid=5012, owner=PC\bob, cmd=C:\Windows\Explorer.EXE' \
  'pid=600, owner=PC\bob, cmd="C:\Windows\explorer.exe" /factory,{x}' 'pid=700, owner=PC\ann, cmd=explorer.exe' > "$STUB_PROCS"
call "$w" status
check "Session: the owners of explorer.exe, each once" '[ $rc = 0 ] && [ "$(session)" = "Session   : explorer.exe runs as PC\\ann, PC\\bob" ]'
[ "$(grep -c . "$STUB_LOG")" = 3 ] && ok "Session: no vmrun call beyond list, checkToolsState and listProcessesInGuest" || bad "Session: extra vmrun calls"
printf '%s\r\n' 'pid=4, owner=NT AUTHORITY\SYSTEM, cmd=System' 'pid=9, owner=PC\bob, cmd=C:\tools\notepad.exe C:\Windows\explorer.exe' \
  'pid=10, owner=PC\bob, cmd=C:\Users\bob\explorer.exe' 'pid=11, owner=PC\bob, cmd=C:\Windows\explorer.exe.bak' > "$STUB_PROCS"
call "$w" status
check "Session: none without an explorer.exe from the Windows folder" '[ $rc = 0 ] && grep -q "^Session   : none " <<<"$out"'
printf '%s\r\n' 'pid=5012, owner=, cmd=C:\Windows\explorer.exe' > "$STUB_PROCS"
call "$w" status; check "Session: explorer.exe without an owner" '[ $rc = 0 ] && grep -q "^Session   : explorer.exe runs (its owner" <<<"$out"'
: > "$STUB_PROCS"
call "$w" status; check "Session: unknown when the list has no process lines, status still 0" '[ $rc = 0 ] && grep -q "^Session   : unknown " <<<"$out"'
STUB_SECRET=wrong call "$w" status; check "Session: not printed when the login fails" '[ $rc = 11 ] && ! grep -q "^Session" <<<"$out"'
call "$w" run 'C:\w\a.PS1'; check "run: a .ps1 goes to powershell.exe" 'grep -qF "cmd.exe /c powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\w\a.PS1" "$STUB_LOG"'
call "$w" run 'C:\w\a.cmd'; check "run: a .cmd goes to cmd.exe" 'grep -qF "cmd.exe /c C:\w\a.cmd" "$STUB_LOG"'
unset STUB_PROCS; printf '%s\n' "$linux_cfg" > "$VM_AGENT_BRIDGE_CONFIG"

# No path with a space here: $v is split into words on purpose.
for v in status "job $T/a.sh" "push $T/a.sh $T/gx" "pull $T/gx $T/x" "run $T/gx" "raw listProcessesInGuest"; do
  printf '#!/bin/bash\na=(1 2 3); echo "n=${#a[@]}"; exit 7\n' > "$T/a.sh"
  # shellcheck disable=SC2086
  STUB_SECRET=missing call "$w" $v; check "unreadable secret, $v: exit 1 and no login attempt" '[ $rc = 1 ] && no_login'
  # shellcheck disable=SC2086
  STUB_SECRET=empty call "$w" $v;   check "empty secret, $v: exit 1 and no login attempt" '[ $rc = 1 ] && no_login'
done

call "$w" job "$T/a.sh"; check "job: bash script with an array returns 7" '[ $rc = 7 ] && grep -q "^n=3$" <<<"$out"'
printf 'echo plain; exit 3\n' > "$T/n.sh"
call "$w" job "$T/n.sh"; check "job: script without a #! line returns 3" '[ $rc = 3 ]'
STUB_MODE=off call "$w" job "$T/a.sh"; check "job: 10 when the VM is off" '[ $rc = 10 ] && no_login'
# a.log of the run above is still in the guest folder.
STUB_RUN=fail call "$w" job "$T/a.sh"
check "job: launcher never started -> exit 1, the old log is not reported" \
  '[ $rc = 1 ] && ! grep -q "^RC=7$" <<<"$out" && ! grep -q "^n=3$" <<<"$out" && grep -q "stub refuses to start" <<<"$out"'
call "$w" job "$T/a.sh"   # put a complete a.log back
STUB_LOGCOPY=fail call "$w" job "$T/a.sh"
check "job: the log cannot be replaced -> stops before running anything" \
  '[ $rc != 0 ] && [ $rc != 7 ] && ! grep -q runProgramInGuest "$STUB_LOG" && ! grep -q "^RC=7$" <<<"$out"'

STUB_SECRET=wrong call "$w" job "$T/a.sh"
check "job: a wrong password gives 11 after exactly one login" '[ $rc = 11 ] && [ "$(grep -c pw=set "$STUB_LOG")" = 1 ]'
STUB_MODE=tools_down call "$w" job "$T/a.sh"; check "job: 13 when VMware Tools are not running" '[ $rc = 13 ]'
printf 'printf no-newline\n' > "$T/nl.sh"
call "$w" job "$T/nl.sh"; check "job: output without a final newline still returns 0" '[ $rc = 0 ] && grep -q "^no-newline$" <<<"$out"'

head -c 100000 /dev/urandom > "$T/b"
call "$w" push "$T/b" "$g/b"; r1=$rc; call "$w" pull "$g/b" "$T/b2"
check "push and pull round-trip" '[ $r1 = 0 ] && [ $rc = 0 ] && cmp -s "$T/b" "$T/b2"'
for v in "push $T/b $T/gx" "pull $T/gx $T/b2" "run $T/gx"; do
  # shellcheck disable=SC2086
  STUB_SECRET=wrong call "$w" $v; check "$v: 11 after one refused login" '[ $rc = 11 ] && [ "$(grep -c pw=set "$STUB_LOG")" = 1 ] && grep -q "Invalid user name" <<<"$out"'
  for m in tools_down tools_down_guest; do
    # shellcheck disable=SC2086
    STUB_MODE=$m call "$w" $v; check "$v: 13 when VMware Tools do not answer ($m)" '[ $rc = 13 ] && grep -q "Tools are not running" <<<"$out"'
  done
done
STUB_MODE=tools_down_guest call "$w" status; check "status: 13 for the second Tools text" '[ $rc = 13 ]'
mkdir -p "$g/d" "$T/hd"; call "$w" push "$T/b" "$g/d/"; check "push to a folder with a final slash" '[ $rc = 0 ] && cmp -s "$T/b" "$g/d/b"'
call "$w" pull "$g/d/b" "$T/hd"; check "pull into an existing folder" '[ $rc = 0 ] && cmp -s "$T/b" "$T/hd/b" && grep -q "^pulled .* -> $T/hd/b\$" <<<"$out"'
STUB_MODE=off call "$w" push "$T/b" "$g/b"; check "push: 10 when the VM is off" '[ $rc = 10 ] && no_login'
printf 'exit 4\n' > "$g/r.sh"; call "$w" run "$g/r.sh"; check "run: passes vmrun's exit code through (4)" '[ $rc = 4 ]'
printf 'sleep 1; echo x > "%s/nw"\n' "$g" > "$g/nw.sh"; call "$w" run "$g/nw.sh" --no-wait; sleep 2
check "run --no-wait: returns 0 and the script finishes later" '[ $rc = 0 ] && [ -f "$g/nw" ]'
call "$w" raw listProcessesInGuest; check "raw" '[ $rc = 0 ] && grep -q "Process list: 2" <<<"$out"'
call "$w" reboot; check "reboot: soft reset, no login" '[ $rc = 0 ] && grep -q "^reset pw=none vp=none args=soft$" "$STUB_LOG"'
check "reboot: a soft one is called graceful" 'grep -q "requested (graceful)" <<<"$out" && ! grep -q "NOT graceful" <<<"$out"'
export STUB_HARD=1; call "$w" reboot; unset STUB_HARD
check "reboot: a fallback to a hard reset is reported" '[ $rc = 0 ] && grep -q "NOT graceful" <<<"$out"'
call "$w" reboot; check "reboot: an old hard reset in the log is not reported again" '[ $rc = 0 ] && ! grep -q "NOT graceful" <<<"$out"'
check "job folder on the host: for its owner only" '[ -d "$T/cfg/jobs" ] && ls -ld "$T/cfg/jobs" | grep -q "^drwx------"' 

s=$SECONDS; o="$("$w" raw start gui)"; r1=$?
check "raw start: returns while the VMware window is still open" '[ $r1 = 0 ] && [ $((SECONDS-s)) -lt 8 ] && grep -q "^started$" <<<"$o"'

# ---- encrypted image. The fake's two error texts were seen from the real vmrun on Linux
# (Workstation 26.5), after "Error: Cannot open VM: <path>, ", with exit code 255.
plain_cfg="$(cat "$VM_AGENT_BRIDGE_CONFIG")"
no_vmrun() { [ ! -s "$STUB_LOG" ]; }
export STUB_VP='image pw'
call "$w" status
check "encrypted image without vmEncryption: status 11, vmrun's message is shown" \
  '[ $rc = 11 ] && grep -q "password is required" <<<"$out"'
# With the key line of an encrypted .vmx. On a terminal the real vmrun would ask and wait, so every
# call must carry a made-up -vp there. Without a terminal nothing changes.
if command -v python3 >/dev/null 2>&1; then
  cp "$STUB_VM" "$T/vmx.bak"; echo 'encryption.keySafe = "vmware:key/list/(pair/(stub))"' >> "$STUB_VM"
  on_tty() { : > "$STUB_LOG"; rc=0; out="$(python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' "$@" </dev/null 2>&1)" || rc=$?; }
  no_tty() { : > "$STUB_LOG"; rc=0; out="$(python3 -c 'import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:], start_new_session=True))' "$@" </dev/null 2>&1)" || rc=$?; }
  for v in status "run $T/a.sh" "job $T/a.sh" "push $T/a.sh $T/pushed"; do
    # shellcheck disable=SC2086
    on_tty "$w" $v
    check "encrypted .vmx without vmEncryption on a terminal, ${v%% *}: 11, a made-up -vp on every call, names the setup script" \
      '[ $rc = 11 ] && [ -s "$STUB_LOG" ] && ! grep -q "vp=none" "$STUB_LOG" && grep -q "no image password is stored.*new-vm-encryption-credential.sh" <<<"$out"'
  done
  no_tty "$w" status
  check "encrypted .vmx without vmEncryption, no terminal: 11 and no made-up -vp" '[ $rc = 11 ] && ! grep -q "vp=set" "$STUB_LOG"'
  STUB_VP='' STUB_REMEMBERED=1 no_tty "$w" status
  check "encrypted .vmx that opens without our password, no terminal: 0" '[ $rc = 0 ]'
  cp "$T/vmx.bak" "$STUB_VM"
else echo "SKIP: encrypted VM on a terminal (python3 not found)"; fi
jq '.vmEncryption={store:"secret-tool",ref:"vmware-vm-encryption-123"}' <<<"$plain_cfg" > "$VM_AGENT_BRIDGE_CONFIG"
call "$w" status
check "encrypted image: status 0, and every vmrun call carries -vp" \
  '[ $rc = 0 ] && ! grep -q "vp=none" "$STUB_LOG" && grep -q "^listProcessesInGuest pw=set vp=set" "$STUB_LOG"'
call "$w" job "$T/a.sh"; check "encrypted image: job returns 7" '[ $rc = 7 ] && ! grep -q "vp=none" "$STUB_LOG"'
call "$w" reboot; check "encrypted image: reboot carries -vp and no login" '[ $rc = 0 ] && grep -q "^reset pw=none vp=set args=soft$" "$STUB_LOG"'
for v in snapshot deleteSnapshot; do
  call "$w" raw "$v" s1; check "encrypted image, raw $v while it runs: vmrun's code, and the hint to suspend" '[ $rc = 255 ] && grep -q "WARN: suspend first.*raw $v" <<<"$out"'
  STUB_MODE=suspended call "$w" raw "$v" s1; check "encrypted image, raw $v while suspended: 0 without a hint" '[ $rc = 0 ] && ! grep -q WARN <<<"$out"'
done
STUB_VMSECRET=wrong call "$w" status; check "encrypted image, wrong image password: status 11" '[ $rc = 11 ] && grep -q "Incorrect password" <<<"$out"'
for v in status "job $T/a.sh" reboot "raw listSnapshots"; do
  # shellcheck disable=SC2086
  STUB_VMSECRET=missing call "$w" $v; check "unreadable image password, $v: exit 1 and vmrun is not called" '[ $rc = 1 ] && no_vmrun'
  # shellcheck disable=SC2086
  STUB_VMSECRET=empty call "$w" $v;   check "empty image password, $v: exit 1 and vmrun is not called" '[ $rc = 1 ] && no_vmrun'
done
jq '.vmEncryption={store:"dpapi",ref:"vmware-vm-encryption.cred"}' <<<"$plain_cfg" > "$VM_AGENT_BRIDGE_CONFIG"
call "$w" status
check "vmEncryption copied from a Windows config (dpapi): exit 1, names the Unix setup script" \
  '[ $rc = 1 ] && no_vmrun && grep -q "new-vm-encryption-credential.sh" <<<"$out"'
jq '.vmEncryption={store:"secret-tool"}' <<<"$plain_cfg" > "$VM_AGENT_BRIDGE_CONFIG"
call "$w" status; check "vmEncryption without ref: exit 1 and vmrun is not called" '[ $rc = 1 ] && no_vmrun'
jq '.vmEncryption=null' <<<"$plain_cfg" > "$VM_AGENT_BRIDGE_CONFIG"
STUB_VP='' call "$w" status; check "vmEncryption null: treated as an ordinary VM" '[ $rc = 0 ] && ! grep -q "vp=set" "$STUB_LOG"'
unset STUB_VP

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "All checks passed."
