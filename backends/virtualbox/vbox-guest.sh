#!/usr/bin/env bash
# vm-agent-bridge backend for Oracle VirtualBox on macOS/Linux (VBoxManage guestcontrol).
# Verbs: status [--profile p] | push <host> <guest> | pull <guest> <host> | run <guestScript> [--no-wait]
#        reboot | job <hostScript> [--profile p] | raw <guestcontrol-subcommand> [args...]
# Password goes to VBoxManage through a pipe (--passwordfile stdin), never argv and never a file.
# Status: reference implementation (VBoxManage 7.x manual). Exercised only against a fake
# VBoxManage (tests/test-vbox-stub.sh), not yet on a live guest.
# Exit codes of "status": 0 ok, 10 VM not running, 11 login failed, 13 Guest Additions not ready
# or not answering. push, pull, run, reboot and job also stop with 10 when the VM is not running.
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
[ "$VAB_BACKEND" = "virtualbox" ] || echo "warning: config backend is '$VAB_BACKEND', using virtualbox wrapper" >&2
vbox="${VBOXMANAGE:-$(command -v VBoxManage || true)}"
[ -n "$vbox" ] || vab_die "VBoxManage not found; set VBOXMANAGE"

# Earlier versions wrote the password to a short-lived file here. Remove one that a SIGKILL or a
# power loss left behind.
if [ -n "$VAB_CRED_DIR" ] && [ -d "$VAB_CRED_DIR" ]; then
  find "$VAB_CRED_DIR" -maxdepth 1 -type f -name '.tmp-passwordfile.*' -mmin +60 -exec rm -f {} + 2>/dev/null || true
fi
# Needs vab_load_auth first. Without a loaded password it does not call VBoxManage at all.
# The password goes through a pipe, so there is no file to clean up however the script ends.
# "stdin" is a special name for VBoxManage (readPasswordFile in its source; the
# manual names it only for "unattended").
# Not a here-string: bash before 5.1 writes those to a temp file.
# "status" sets "bound" to put a time limit in front of its probe, as vmrun-guest.sh does.
bound=()
vbox_guest() {  # vbox_guest <sub> [args...]
  local sub="$1"; shift
  vab_require_auth || return 1
  ${bound[@]+"${bound[@]}"} "$vbox" guestcontrol "$VAB_VM" "$sub" --username "$VAB_AUTH_USER" --passwordfile stdin "$@" < <(printf '%s' "$VAB_AUTH_PW")
}
# make_guest_dir <dir>: the first login of push and job. Its failure is ignored (the directory may
# exist), except a refused login: every further call would be one more failed login and could lock
# the guest account.
make_guest_dir() {
  local out
  out="$(vbox_guest mkdir --parents "$1" 2>&1)" && return 0
  if grep -Eqi 'not able to logon|used to logon|VERR_AUTHENTICATION|VERR_ACCOUNT|VERR_PASSWORD' <<<"$out"; then
    printf '%s\n' "$out" >&2
    echo "vm-agent-bridge: the guest refused the login of profile '$profile'; stopped after one attempt" >&2; exit 11
  fi
}
vm_state() { "$vbox" showvminfo "$VAB_VM" --machinereadable 2>/dev/null | sed -n 's/^VMState="\(.*\)"$/\1/p'; }
require_running() {
  local s; s="$(vm_state || true)"
  [ "$s" = "running" ] || { echo "vm-agent-bridge: VM '$VAB_VM' is not running (state: ${s:-unknown})" >&2; exit 10; }
}
# run_code <code>: "guestcontrol run" returns the guest's exit code plus 32, and 126 for every code
# above 93.
run_code() {
  [ "$1" != 126 ] || echo 'vm-agent-bridge: the guest exit code is above 93; VBoxManage does not tell which one. "job" does.' >&2
  if [ "$1" -gt 32 ] && [ "$1" -lt 126 ]; then echo "$(($1 - 32))"; else echo "$1"; fi
}
# Sets the array "ra" (no mapfile: macOS ships bash 3.2).
run_args() {
  if [ "$VAB_GUEST_OS" = "windows" ]; then ra=(--exe 'C:\Windows\System32\cmd.exe' -- cmd.exe /c "$1")
  else ra=(--exe /bin/sh -- sh "$1"); fi
}

case "$cmd" in
  status)
    rc=0; info="$("$vbox" showvminfo "$VAB_VM" --machinereadable 2>&1)" || rc=$?
    if [ "$rc" != 0 ]; then
      # While startvm prepares the VM, showvminfo itself is refused with this text (seen on 7.2.24).
      if grep -q 'only the process started by LaunchVMProcess' <<<"$info"; then
        echo "VM        : $VAB_VM"; echo "Auth ($profile) : UNREACHABLE - the VM is starting"; exit 13
      fi
      echo "$info" >&2; vab_die "showvminfo failed"
    fi
    state="$(echo "$info" | sed -n 's/^VMState="\(.*\)"$/\1/p')"
    ga="$(echo "$info" | sed -n 's/^GuestAdditionsRunLevel=\(.*\)$/\1/p')"
    echo "VM        : $VAB_VM"; echo "Power     : $state"; echo "Additions : run level $ga"
    # Starting up is not off: 13 tells a polling caller to wait, 10 to start the VM.
    case "$state" in starting|restoring) echo "Auth ($profile) : UNREACHABLE - the VM is $state"; exit 13 ;; esac
    [ "$state" = "running" ] || exit 10
    # Before the first login. A secret that cannot be read ends the script here with 1; it is
    # not reported as a failed login (11).
    vab_load_auth "$profile"
    if [ "$VAB_GUEST_OS" = "windows" ]; then who=(--exe 'C:\Windows\System32\whoami.exe' --wait-stdout -- whoami); else who=(--exe /usr/bin/id --wait-stdout -- id -un); fi
    vab_status_limit
    rc=0; out="$(vbox_guest run "${who[@]}" 2>&1)" || rc=$?
    # The texts are those of GuestSessionImpl.cpp, GuestProcessImpl.cpp and GuestCtrlImpl.cpp (7.1).
    if [ "$rc" = 0 ]; then
      echo "Auth ($profile) : OK ($out)"
      if [ "$VAB_GUEST_OS" = "windows" ]; then
        # One more guest call, after the login has worked. Whatever it returns, status stays 0.
        rc=0; out="$(vbox_guest run --exe 'C:\Windows\System32\tasklist.exe' --wait-stdout -- tasklist /fo csv /nh /fi 'IMAGENAME eq explorer.exe' 2>&1)" || rc=$?
        if [ "$rc" = 0 ]; then echo "Session   : $(printf '%s\n' "$out" | vab_session_from_tasklist)"
        elif vab_timed_out "$rc"; then echo "Session   : unknown (tasklist in the guest did not answer within $limit s)"
        else echo "Session   : unknown (tasklist in the guest failed: $(printf '%s' "$out" | tr '\n' ' '))"; fi
      fi
    elif vab_timed_out "$rc"; then
      echo "Auth ($profile) : UNREACHABLE - guest did not answer within $limit s (VM_AGENT_BRIDGE_STATUS_TIMEOUT)"; exit 13
    elif grep -Eqi 'execution service is not (ready|available)|Guest Additions are not installed or not ready|did not respond within time' <<<"$out"; then
      echo "Auth ($profile) : UNREACHABLE - $out"; exit 13
    else echo "Auth ($profile) : FAILED - $out"; exit 11; fi ;;
  push)  [ ${#args[@]} -eq 2 ] || vab_die "usage: push <hostPath> <guestDir>"
         require_running; vab_load_auth "$profile"
         make_guest_dir "${args[1]}"
         vbox_guest copyto --target-directory "${args[1]}" "${args[0]}" && echo "pushed ${args[0]} -> ${args[1]}" ;;
  pull)  [ ${#args[@]} -eq 2 ] || vab_die "usage: pull <guestPath> <hostDir>"
         require_running; vab_load_auth "$profile"
         mkdir -p "${args[1]}"; vbox_guest copyfrom --target-directory "${args[1]}" "${args[0]}" && echo "pulled ${args[0]} -> ${args[1]}" ;;
  run)   [ ${#args[@]} -eq 1 ] || vab_die "usage: run <guestScript> [--no-wait]"
         require_running; vab_load_auth "$profile"
         run_args "${args[0]}"
         # Only "start" returns at once; "run" waits for the end of the program even without --wait-*.
         if [ "$no_wait" = 1 ]; then vbox_guest start "${ra[@]}"; exit; fi
         rc=0; vbox_guest run --wait-stdout --wait-stderr "${ra[@]}" || rc=$?
         exit "$(run_code "$rc")" ;;
  reboot)
    require_running; vab_load_auth "$profile"
    if [ "$VAB_GUEST_OS" = "windows" ]; then vbox_guest run --exe 'C:\Windows\System32\shutdown.exe' -- shutdown /r /t 5   # time for "run" to report its exit code
    else vbox_guest run --exe /bin/sh -- sh -c 'systemctl reboot || reboot'; fi
    echo 'reboot requested. Poll "status" until Additions run level is back.' ;;
  job)
    [ ${#args[@]} -eq 1 ] || vab_die "usage: job <hostScript> [--profile p]"
    vab_check_job_script "${args[0]}"
    host_script="$(cd "$(dirname "${args[0]}")" && pwd)/$(basename "${args[0]}")"
    leaf="$(basename "$host_script")"; base="${leaf%.*}"
    job_dir="$(vab_job_dir)"
    guest_script="$(vab_guest_path "$leaf")"; guest_launcher="$(vab_guest_path "$base$(vab_launcher_ext)")"; guest_log="$(vab_guest_path "$base.log")"
    host_launcher="$job_dir/$base$(vab_launcher_ext)"; host_log="$job_dir/$base.log"
    require_running; vab_load_auth "$profile"
    make_guest_dir "$VAB_GUEST_WORK_DIR"
    vab_launcher_text "$guest_script" "$guest_log" > "$host_launcher"
    # The third file replaces any log of an earlier job with this name. If the copy fails,
    # "set -e" stops the job here, before anything runs.
    vab_job_marker "$host_log"
    vbox_guest copyto --target-directory "$VAB_GUEST_WORK_DIR" "$host_script" "$host_launcher" "$host_log"
    run_args "$guest_launcher"
    # The launcher ends with "echo RC=...", so it returns 0 whatever the script returned.
    run_rc=0; vbox_guest run --wait-stdout --wait-stderr "${ra[@]}" || run_rc=$?
    rm -f "$host_log"
    vbox_guest copyfrom --target-directory "$job_dir" "$guest_log"
    echo "---- $leaf (guest log: $guest_log, host copy: $host_log) ----"
    vab_job_result "$host_log" "$run_rc" ;;
  raw)   [ ${#args[@]} -ge 1 ] || vab_die "usage: raw <guestcontrol-subcommand> [args...]"
         vab_load_auth "$profile"
         vbox_guest "${args[0]}" "${args[@]:1}" ;;
  *) vab_die "unknown verb '$cmd'" ;;
esac
