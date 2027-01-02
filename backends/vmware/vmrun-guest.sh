#!/usr/bin/env bash
# vm-agent-bridge backend for VMware Fusion / Workstation on macOS or Linux (vmrun).
# Same verbs as vmrun-guest.ps1:
#   status [--profile p] | push <host> <guest> | pull <guest> <host> | run <guestScript> [--no-wait]
#   reboot | job <hostScript> [--profile p] | raw <vmrunCommand> [args...]
# Status: checked against a fake vmrun (tests/test-vmrun-stub.sh) and on a live Linux guest from a
# Linux host (Workstation 26.5, Ubuntu 24.04 guest): status, push, pull, run, job, reboot, raw.
# The same on a live Windows 11 guest, from Git Bash on a Windows host with a stand-in for
# secret-tool, and on a live Linux ARM guest from a Mac (Fusion 13.6.4, Apple M2). "run" exits
# with the guest program's own exit code (vmrun on Linux and macOS passes it through).
# Exit codes of "status": 0 ok, 10 VM not running, 11 login failed, 13 VMware Tools not running
# or not answering. push, pull, run and job also stop with 10 when the VM is not running, with 11
# after a refused login and with 13 when VMware Tools do not answer.
# Encrypted VM images: when config.json has "vmEncryption" (written by
# setup/unix/new-vm-encryption-credential.sh), every vmrun call gets -vp <image password>, as in
# vmrun-guest.ps1. Checked with the real vmrun on Linux, on a powered-off and on a running
# encrypted VM (start, status, push, pull, run, job). Without the entry, "status" on a running
# encrypted VM ends with 11 and vmrun's "A password is required for this operation".
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/common.sh
. "$here/../../lib/common.sh"

profile="user" no_wait=0 args=()
cmd="${1:-}"; shift || true
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) [ $# -ge 2 ] || vab_die "--profile needs a value"; profile="$2"; shift 2 ;;
    --no-wait) no_wait=1; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
[ -n "$cmd" ] || vab_die "usage: $(basename "$0") <status|push|pull|run|reboot|job|raw> ..."

vab_load_config
[ "$VAB_BACKEND" = "vmware" ] || echo "warning: config backend is '$VAB_BACKEND', using vmware wrapper" >&2
# Before the first vmrun call. A stored image password that cannot be read ends the script with 1.
vab_load_vm_encryption

if [ -n "${VMRUN:-}" ]; then vmrun="$VMRUN"
elif command -v vmrun >/dev/null 2>&1; then vmrun="$(command -v vmrun)"
elif [ -x "/Applications/VMware Fusion.app/Contents/Public/vmrun" ]; then vmrun="/Applications/VMware Fusion.app/Contents/Public/vmrun"
else vab_die "vmrun not found; set VMRUN"; fi
host_type="ws"; [ "$(uname -s)" = "Darwin" ] && host_type="fusion"

# "status" puts a time limit in front of its probes when the host has one (coreutils timeout;
# macOS ships none, "brew install coreutils" gives gtimeout). Empty for the other verbs.
bound=()
# -vp unlocks an encrypted image; empty array for an ordinary VM. It comes before -gu/-gp.
vp=(); [ -z "$VAB_VM_PW" ] || vp=(-vp "$VAB_VM_PW")
# Encrypted, but no image password is stored: without -vp vmrun asks for it on the terminal and
# waits for good (seen with Fusion 13.6.4). A made-up one is refused at once. Only on a terminal:
# without one vmrun does not wait, and a VM that opens without our password must stay usable.
if [ -z "$VAB_VM_PW" ] && grep -aqi '^encryption\.keySafe' "$VAB_VM" 2>/dev/null && (: > /dev/tty) 2>/dev/null; then
  echo "vm-agent-bridge: this VM is encrypted and no image password is stored. The user must run setup/unix/new-vm-encryption-credential.sh" >&2
  vp=(-vp "vab-made-up-$RANDOM$RANDOM")
fi
vmrun_plain() { ${bound[@]+"${bound[@]}"} "$vmrun" -T "$host_type" ${vp[@]+"${vp[@]}"} "$@"; }
# Needs vab_load_auth first. Without a loaded password it does not call vmrun at all.
vmrun_auth() {
  vab_require_auth || return 1
  ${bound[@]+"${bound[@]}"} "$vmrun" -T "$host_type" ${vp[@]+"${vp[@]}"} -gu "$VAB_AUTH_USER" -gp "$VAB_AUTH_PW" "$@"
}
# When VMware Tools stop while a guest program runs, vmrun never learns that the program ended, even
# after Tools are back (seen on 26.5; other guest calls end by themselves with "Tools are not
# running"). checkToolsState keeps saying "running", but the host's vmware.log shows the stop.
# tools_stop_line: the last such line, or nothing (no log, or a version that writes other lines).
tools_stop_line() {
  tail -c 1000000 "$(dirname "$VAB_VM")/vmware.log" 2>/dev/null |
    grep -aE 'TOOLS: appName=toolbox, oldStatus=[0-9]+, status=0,' | tail -n 1 || true
}
# hard_resets: how often vmware.log tells of a hard reset after a failed soft one. 0 without a log.
hard_resets() {
  local n; n="$(grep -ac 'Trying hard reset' "$(dirname "$VAB_VM")/vmware.log" 2>/dev/null || true)"
  echo "${n:-0}"
}
# tools_watch <pidfile> <line>: ends the process in pidfile and empties the file, 10 s after a stop
# line other than <line> (the program may end just then), or at once when this script was killed.
tools_watch() {
  local line pid left=10
  while [ -f "$1" ] && kill -0 $$ 2>/dev/null && [ "$left" -gt 0 ]; do
    if [ "$left" = 10 ]; then line="$(tools_stop_line)"; fi
    if [ -n "$line" ] && [ "$line" != "$2" ]; then left=$((left - 1)); fi
    sleep 1
  done
  [ -f "$1" ] || return 0
  pid="$(cat "$1")"
  if [ "$pid" != 0 ]; then : > "$1"; kill "$pid" 2>/dev/null || true; sleep 2; kill -9 "$pid" 2>/dev/null || true; fi
  kill -0 $$ 2>/dev/null || rm -f "$1"
}
# vmrun_program <args...>: vmrun_auth for runProgramInGuest. Returns 13 when tools_watch ended it.
vmrun_program() {
  local rc=0 pidfile watcher before
  vab_require_auth || return 1
  before="$(tools_stop_line)"   # here and not in the "&" line: that would read it after the start
  pidfile="$(mktemp)"; echo 0 > "$pidfile"
  tools_watch "$pidfile" "$before" </dev/null >/dev/null 2>&1 & watcher=$!
  # "sh" writes its process id down and becomes vmrun. vmrun stays in the foreground for Ctrl-C.
  # shellcheck disable=SC2016
  sh -c 'echo $$ > "$0"; exec "$@"' "$pidfile" \
    "$vmrun" -T "$host_type" ${vp[@]+"${vp[@]}"} -gu "$VAB_AUTH_USER" -gp "$VAB_AUTH_PW" "$@" || rc=$?
  if [ ! -s "$pidfile" ]; then
    rc=13
    echo "VMware Tools stopped or restarted while the guest program was running, and vmrun does not return after that. The program may still run, or may have ended; look at its output in the guest before you start it again."
  fi
  rm -f "$pidfile"; kill "$watcher" 2>/dev/null || true; wait "$watcher" 2>/dev/null || true
  return "$rc"
}
# The list is captured first: "vmrun list | grep -q" can end vmrun with SIGPIPE, and with
# pipefail a running VM would then be reported as not running.
is_running() { local l; l="$(vmrun_plain list 2>/dev/null || true)"; grep -Fxq "$VAB_VM" <<<"$l"; }
# For a VM that is not running: a mistyped path must not look like a VM that is off.
require_vmx() { [ -f "$VAB_VM" ] || vab_die "the VM file '$VAB_VM' does not exist. Check 'vm' in $VAB_CONFIG"; }
require_running() { is_running || { require_vmx; echo "vm-agent-bridge: VM '$VAB_VM' is not running" >&2; exit 10; }; }
# vmrun's texts for a refused guest login, then those for a wrong or missing image password.
login_refused='Invalid user name or password|Incorrect password|password is required|Authentication for encrypted virtual machine failed'
# vmrun_op <args...>: one guest call for push, pull and run. vmrun prints its errors on stdout.
# Returns vmrun's code, 11 for a refused login, or 13 when VMware Tools do not answer. vmrun has
# two texts for that: "The VMware Tools are not running in the virtual machine" and "VMware Tools
# are not running in the guest" (the second seen live from copyFileFromHostToGuest on a slow
# guest; the file had arrived all the same, so after 13 check before you repeat a "run").
vmrun_op() {
  local o rc=0
  if [ "$1" = runProgramInGuest ]; then o="$(vmrun_program "$@")" || rc=$?; else o="$(vmrun_auth "$@")" || rc=$?; fi
  [ -z "$o" ] || printf '%s\n' "$o"
  case "$o" in *'VMware Tools stopped or restarted'*) tools_stopped=1 ;; esac
  if [ "$rc" != 0 ] && grep -Eqi "$login_refused" <<<"$o"; then return 11; fi
  if [ "$rc" != 0 ] && grep -qi 'Tools are not running' <<<"$o"; then return 13; fi
  return "$rc"
}
# Sets the array "ia". Not printed and read back with mapfile: that needs bash 4, and macOS
# ships bash 3.2.
interp_args() {
  if [ "$VAB_GUEST_OS" = "windows" ]; then
    case "$1" in
      *" "*) vab_die "guest script path must not contain spaces" ;;
      # cmd.exe does not run a .ps1: it asks Windows to open it. Through cmd.exe and not directly:
      # vmrun puts quotes around each argument, and powershell.exe then takes them for one word.
      *.[Pp][Ss]1) ia=('C:\Windows\System32\cmd.exe' "/c powershell.exe -NoProfile -ExecutionPolicy Bypass -File $1") ;;
      *) ia=('C:\Windows\System32\cmd.exe' "/c $1") ;;
    esac
  else ia=('/bin/sh' "$1"); fi
}
# The first login of "job". When the call fails for any reason other than a missing directory the
# job stops: with a wrong password every further call would be one more failed login and could
# lock the guest account.
ensure_workdir() {
  local o rc=0
  o="$(vmrun_auth directoryExistsInGuest "$VAB_VM" "$VAB_GUEST_WORK_DIR" 2>/dev/null)" || rc=$?
  case "$o" in *"not exist"*) ;; *exists*) return 0 ;; *)
    if [ "$rc" != 0 ]; then
      printf '%s\n' "$o" >&2
      echo "vm-agent-bridge: the first guest call failed (vmrun returned $rc); the job was not started and no further login was tried" >&2
      if grep -Eqi "$login_refused" <<<"$o"; then exit 11; fi
      if grep -qi 'Tools are not running' <<<"$o"; then exit 13; fi
      exit 1
    fi ;;
  esac
  vmrun_auth createDirectoryInGuest "$VAB_VM" "$VAB_GUEST_WORK_DIR" >/dev/null 2>&1 || true
}

case "$cmd" in
  status)
    echo "VM        : $VAB_VM"
    if is_running; then echo "Power     : running"; else echo "Power     : not running"; require_vmx; exit 10; fi
    # Before the first login. A secret that cannot be read ends the script here with 1; it is
    # not reported as a failed login (11).
    vab_load_auth "$profile"
    vab_status_limit
    tools="$(vmrun_plain checkToolsState "$VAB_VM" 2>/dev/null || true)"
    echo "Tools     : ${tools:-unknown}"
    # vmrun prints its errors on stdout and, on a Linux host, a two-line note first: "[AppLoader]
    # Use shipped ..." and 'An up-to-date "libaio" or "libaio1" package ...' (seen on Workstation
    # for Linux; which stream the second line uses was not separated).
    rc=0; out="$(vmrun_auth listProcessesInGuest "$VAB_VM" 2>&1)" || rc=$?
    out="$(printf '%s\n' "$out" | grep -v -e '^\[AppLoader\]' -e '^An up-to-date "libaio"' || true)"
    if [ "$rc" = 0 ]; then
      echo "Auth ($profile) : OK ($(printf '%s\n' "$out" | head -n1))"
      # From the process list that the probe already returned: no further guest call.
      [ "$VAB_GUEST_OS" != "windows" ] || echo "Session   : $(printf '%s\n' "$out" | vab_session_from_process_list)"
    elif vab_timed_out "$rc"; then
      echo "Auth ($profile) : UNREACHABLE - guest agent did not answer within $limit s (VM_AGENT_BRIDGE_STATUS_TIMEOUT)"; exit 13
    elif printf '%s' "$out" | grep -qi 'Tools are not running'; then
      echo "Auth ($profile) : SKIPPED - guest agent not running (guest still booting, or halted)"; exit 13
    # 11 tells the caller not to try again, so only a refused login gives it.
    elif grep -Eqi "$login_refused|Authentication failure" <<<"$out"; then echo "Auth ($profile) : FAILED - $out"; exit 11
    else echo "Auth ($profile) : UNKNOWN - vmrun exit $rc: $out"; exit 1; fi ;;
  push)  [ ${#args[@]} -eq 2 ] || vab_die "usage: push <hostPath> <guestPath>"
         require_running; vab_load_auth "$profile"
         sep=/; [ "$VAB_GUEST_OS" != "windows" ] || sep='\'
         dest="$(vab_copy_dest "${args[0]}" "${args[1]}" "$sep" 0)"
         vmrun_op copyFileFromHostToGuest "$VAB_VM" "${args[0]}" "$dest" && echo "pushed ${args[0]} -> $dest" ;;
  pull)  [ ${#args[@]} -eq 2 ] || vab_die "usage: pull <guestPath> <hostPath>"
         require_running; vab_load_auth "$profile"
         is_dir=0; [ ! -d "${args[1]}" ] || is_dir=1
         dest="$(vab_copy_dest "${args[0]}" "${args[1]}" / "$is_dir")"
         vmrun_op copyFileFromGuestToHost "$VAB_VM" "${args[0]}" "$dest" && echo "pulled ${args[0]} -> $dest" ;;
  run)   [ ${#args[@]} -eq 1 ] || vab_die "usage: run <guestScript> [--no-wait]"
         require_running; vab_load_auth "$profile"
         interp_args "${args[0]}"
         if [ "$no_wait" = 1 ]; then vmrun_op runProgramInGuest "$VAB_VM" -noWait "${ia[@]}"; else vmrun_op runProgramInGuest "$VAB_VM" "${ia[@]}"; fi ;;
  reboot)
         # "reset soft" falls back to a hard reset when Tools cannot take the request, for example a
         # few seconds after a boot. vmrun then still returns 0 and prints nothing; only the host's
         # vmware.log says so (seen on Fusion 13.6.4).
         before="$(hard_resets)"
         vmrun_plain reset "$VAB_VM" soft
         if [ "$(hard_resets)" -gt "$before" ]; then
           echo 'reboot done. Poll "status" until it ends with 0.'
           echo 'WARN: NOT graceful: the guest did not take the request and VMware reset it hard (vmware.log: "Trying hard reset"). Unsaved work in the guest may be lost.' >&2
         else echo 'reboot requested (graceful). Poll "status" until it ends with 0.'; fi ;;
  job)
    [ ${#args[@]} -eq 1 ] || vab_die "usage: job <hostScript> [--profile p]"
    vab_check_job_script "${args[0]}"
    host_script="$(cd "$(dirname "${args[0]}")" && pwd)/$(basename "${args[0]}")"
    leaf="$(basename "$host_script")"; base="${leaf%.*}"
    case "$leaf" in *" "*) vab_die "script file name must not contain spaces";; esac
    job_dir="$(vab_job_dir)"
    guest_script="$(vab_guest_path "$leaf")"
    guest_launcher="$(vab_guest_path "$base$(vab_launcher_ext)")"
    guest_log="$(vab_guest_path "$base.log")"
    host_launcher="$job_dir/$base$(vab_launcher_ext)"
    host_log="$job_dir/$base.log"
    require_running; vab_load_auth "$profile"
    ensure_workdir
    vab_launcher_text "$guest_script" "$guest_log" > "$host_launcher"
    vmrun_op copyFileFromHostToGuest "$VAB_VM" "$host_script" "$guest_script"
    vmrun_op copyFileFromHostToGuest "$VAB_VM" "$host_launcher" "$guest_launcher"
    # Replace any log of an earlier job with this name. If this copy fails, "set -e" stops the
    # job here, before anything runs.
    vab_job_marker "$host_log"
    vmrun_op copyFileFromHostToGuest "$VAB_VM" "$host_log" "$guest_log"
    interp_args "$guest_launcher"
    # The launcher ends with "echo RC=...", so it returns 0 whatever the script returned.
    tools_stopped=0 run_rc=0; vmrun_op runProgramInGuest "$VAB_VM" "${ia[@]}" || run_rc=$?
    if [ "$tools_stopped" = 1 ]; then echo "Its log in the guest: $guest_log"; exit 13; fi
    rm -f "$host_log"
    vmrun_op copyFileFromGuestToHost "$VAB_VM" "$guest_log" "$host_log"
    echo "---- $leaf (guest log: $guest_log, host copy: $host_log) ----"
    vab_job_result "$host_log" "$run_rc" ;;
  raw)   [ ${#args[@]} -ge 1 ] || vab_die "usage: raw <vmrunCommand> [args...]"
         vab_load_auth "$profile"
         if [ "${args[0]}" = start ]; then
           # Through a file: the VMware window stays open and would hold a pipe of the caller open.
           f="$(mktemp)"; trap 'rm -f "$f"' EXIT
           rc=0; vmrun_auth "${args[0]}" "$VAB_VM" "${args[@]:1}" </dev/null >"$f" 2>&1 || rc=$?
           cat "$f"; exit "$rc"
         fi
         case "${args[0]}" in snapshot|deleteSnapshot) ;; *) vmrun_auth "${args[0]}" "$VAB_VM" "${args[@]:1}"; exit ;; esac
         rc=0; o="$(vmrun_auth "${args[0]}" "$VAB_VM" "${args[@]:1}")" || rc=$?
         [ -z "$o" ] || printf '%s\n' "$o"
         if [ "$rc" != 0 ] && grep -q 'Authentication for encrypted virtual machine failed' <<<"$o" && is_running; then
           echo "WARN: making or deleting a snapshot of a RUNNING encrypted VM fails with an authentication error even when the password is correct." >&2
           echo "WARN: suspend first, then do it, then start again: raw suspend, raw ${args[0]} <name>, raw start gui. Do not store the password again." >&2
         fi
         exit "$rc" ;;
  *) vab_die "unknown verb '$cmd'" ;;
esac
