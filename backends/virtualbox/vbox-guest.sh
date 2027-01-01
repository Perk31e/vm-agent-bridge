#!/usr/bin/env bash
# vm-agent-bridge backend for Oracle VirtualBox on macOS/Linux (VBoxManage guestcontrol).
# Verbs: status [--profile p] | push <host> <guest> | pull <guest> <host> | run <guestScript> [--no-wait]
#        reboot | job <hostScript> [--profile p] | raw <guestcontrol-subcommand> [args...]
# Password goes to VBoxManage through a pipe (--passwordfile stdin), never argv and never a file.
# Status: every verb was run on live Ubuntu 20.04 and Windows 11 guests (VirtualBox 7.2.24), from Git Bash on a
# Windows host with helpers for the paths and for secret-tool. Not yet: a Linux or macOS host.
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
  if [ ${#bound[@]} = 0 ]; then
    "$vbox" guestcontrol "$VAB_VM" "$sub" --username "$VAB_AUTH_USER" --passwordfile stdin "$@" < <(printf '%s' "$VAB_AUTH_PW")
    return
  fi
  # An ended VBoxManage can leave its guest session open, and a VM takes only 32 of them: after some
  # status calls during a slow start every guest call failed (seen on 7.2.24). Each session name
  # starts with the process id, which "sh" writes down before it becomes VBoxManage. Closing needs no
  # login; whatever it returns does not matter.
  local rc=0 pidfile pid
  pidfile="$(mktemp)"
  # shellcheck disable=SC2016
  "${bound[@]}" sh -c 'echo $$ > "$0"; exec "$@"' "$pidfile" \
    "$vbox" guestcontrol "$VAB_VM" "$sub" --username "$VAB_AUTH_USER" --passwordfile stdin "$@" < <(printf '%s' "$VAB_AUTH_PW") || rc=$?
  pid="$(cat "$pidfile")"; rm -f "$pidfile"
  if vab_timed_out "$rc" && [ -n "$pid" ]; then
    "${bound[@]:0:4}" 10 "$vbox" guestcontrol "$VAB_VM" closesession --session-name "[$pid] VBoxManage*" </dev/null >/dev/null 2>&1 || true
  fi
  return "$rc"
}
# VirtualBox's texts for a login that the guest refused (GuestSessionImpl.cpp; the first one seen on
# 7.2.24).
login_refused='not able to logon|used to logon|VERR_AUTHENTICATION|VERR_ACCOUNT|VERR_PASSWORD'
# Its texts for a guest that does not answer yet (GuestSessionImpl.cpp, GuestProcessImpl.cpp and
# GuestCtrlImpl.cpp, 7.1). The last two were seen on 7.2.24 while the guest shuts down or starts;
# -1073741502 is 0xC0000142.
not_ready='execution service is not (ready|available)|Guest Additions are not installed or not ready|did not respond within time|Error starting guest session \(current status is|Waiting for guest process failed: (-1073741502|VERR_DUPLICATE)'
# full_hint <text>: what to do when earlier calls left too many guest sessions. Waiting does not help,
# so this is not 13. Not closed here: one of them may still run a program.
full_hint() {
  if grep -q 'Maximum number of concurrent guest sessions' <<<"$1"; then
    echo "vm-agent-bridge: all guest sessions of this VM are in use. To close them, which ends the programs they still run: VBoxManage guestcontrol \"$VAB_VM\" closesession --all (again while it reports an error)" >&2
  fi
}
# make_guest_dir <dir>: the first login of push and job. Its failure is ignored (the directory may
# exist), except a refused login: every further call would be one more failed login and could lock
# the guest account.
make_guest_dir() {
  local out
  out="$(vbox_guest mkdir --parents "$1" 2>&1)" && return 0
  if grep -Eqi "$login_refused" <<<"$out"; then
    printf '%s\n' "$out" >&2
    echo "vm-agent-bridge: the guest refused the login of profile '$profile'; stopped after one attempt" >&2; exit 11
  fi
  if grep -Eqi "$not_ready" <<<"$out"; then printf '%s\n' "$out" >&2; echo 'vm-agent-bridge: the guest is not ready' >&2; exit 13; fi
}
# copy_file <copyto|copyfrom> <source> <destination file>. VBoxManage 7.2 takes the destination as a
# file name and refuses an existing folder, so a folder is never passed. 11 for a refused
# login, 13 for a guest that is not ready.
copy_out=""
copy_file() {
  local rc=0
  copy_out="$(vbox_guest "$1" --target-directory "$3" "$2" 2>&1)" || rc=$?
  [ "$rc" = 0 ] && return 0
  full_hint "$copy_out"
  if grep -Eqi "$login_refused" <<<"$copy_out"; then return 11; fi
  if grep -Eqi "$not_ready" <<<"$copy_out"; then return 13; fi
  return "$rc"
}
copy_or_die() { local rc=0; copy_file "$@" || rc=$?; [ "$rc" = 0 ] || { echo "$copy_out" >&2; echo "vm-agent-bridge: $1 $2 -> $3 failed" >&2; exit "$rc"; }; }
# copy_dest <source> <destination> <separator> <is_dir 0|1>: prints the full file name to copy to. A folder is: an
# existing one, a name that ends with a separator, or a last part without an extension that is not
# the name of the source. Everything else is a file name. Same rule in vbox-guest.ps1.
copy_dest() {
  local leaf="${1##*[/\\]}" last="${2##*[/\\]}" d="$2" folder="$4"
  [ -n "$last" ] || folder=1
  if [ "$last" != "$leaf" ]; then case "$last" in *.?*) ;; *) folder=1 ;; esac; fi
  [ "$folder" = 1 ] || { printf '%s\n' "$d"; return; }
  while :; do case "$d" in *[/\\]) d="${d%?}" ;; *) break ;; esac; done
  printf '%s%s%s\n' "$d" "$3" "$leaf"
}
parent_dir() {  # parent_dir <path> <separator>
  local d="${1%"${1##*[/\\]}"}"
  while :; do case "$d" in *[/\\]) d="${d%?}" ;; *) break ;; esac; done
  case "$d" in ''|[A-Za-z]:) d="$d$2" ;; esac
  printf '%s\n' "$d"
}
# read_info: sets "info" and "info_rc". showvminfo locks the VM for a moment, so calls at the same
# time make each other fail, with several texts and even after half of the output (seen on 7.2.24).
# That passes: try again, except for the two errors that do not. The pause is random, or the calls
# would meet again.
collision='lock request pending|The object is not ready|The session is not locked|Failed to assign the machine'
read_info() {
  local try t; t="$(command -v timeout || command -v gtimeout || true)"
  for try in 1 2 3 4 5 6; do
    # A VM process that hangs keeps even showvminfo waiting without an end (seen on 7.2.24).
    info_rc=0; info="$(${t:+"$t" --foreground -k 2 30} "$vbox" showvminfo "$VAB_VM" --machinereadable 2>&1)" || info_rc=$?
    [ "$info_rc" != 0 ] || return 0
    if [ -n "$t" ] && { [ "$info_rc" = 124 ] || [ "$info_rc" = 137 ]; }; then info='no answer within 30 s'; return 0; fi
    if grep -Eq 'Could not find a registered machine|only the process started by LaunchVMProcess' <<<"$info"; then return 0; fi
    [ "$try" = 6 ] || sleep "$((RANDOM % 2)).$((RANDOM % 10))"
  done
}
# While startvm prepares the VM, showvminfo itself is refused with the first text (seen on 7.2.24).
info_busy() {
  if grep -q 'only the process started by LaunchVMProcess' <<<"$info"; then echo 'the VM is starting'
  elif [ "$info" = 'no answer within 30 s' ]; then echo 'VBoxManage showvminfo did not answer within 30 s; the process of the VM may hang'
  elif grep -Eq "$collision" <<<"$info"; then echo 'another VBoxManage call is using the VM'
  else return 1; fi
}
require_running() {
  local s why; read_info
  if [ "$info_rc" != 0 ]; then
    if why="$(info_busy)"; then echo "vm-agent-bridge: VM '$VAB_VM' is not ready: $why" >&2; exit 13; fi
    echo "$info" >&2; vab_die "showvminfo failed"
  fi
  s="$(echo "$info" | sed -n 's/^VMState="\(.*\)"$/\1/p')"
  [ "$s" = "running" ] || { echo "vm-agent-bridge: VM '$VAB_VM' is not running (state: ${s:-unknown})" >&2; exit 10; }
}
# run_code <code>: "guestcontrol run" returns the guest's exit code plus 32, and 126 for every code
# above 93.
run_code() {
  [ "$1" != 126 ] || echo 'vm-agent-bridge: the guest exit code is above 93; VBoxManage does not tell which one. "job" does.' >&2
  if [ "$1" -gt 32 ] && [ "$1" -lt 126 ]; then echo "$(($1 - 32))"; else echo "$1"; fi
}
# guest_stream <sub> [args...]: stdout goes straight through (fd 3). stderr does too (fd 4), and is
# kept in "err" to look for a refused login or a guest that is not ready.
guest_stream() {
  local rc=0
  { err="$( { vbox_guest "$@" 2>&1 1>&3 3>&- 4>&- | while IFS= read -r l || [ -n "$l" ]; do printf '%s\n' "$l" >&4; printf '%s\n' "$l"; done; exit "${PIPESTATUS[0]}"; } )" || rc=$?; } 3>&1 4>&2
  return "$rc"
}
# Sets the array "ra" (no mapfile: macOS ships bash 3.2).
run_args() {
  if [ "$VAB_GUEST_OS" != "windows" ]; then ra=(-- /bin/sh "$1"); return; fi
  # cmd.exe does not run a .ps1: it asks Windows to open it, and the call never ends.
  case "$1" in
    *.[Pp][Ss]1) ra=(-- 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -ExecutionPolicy Bypass -File "$1") ;;
    *) ra=(-- 'C:\Windows\System32\cmd.exe' /c "$1") ;;
  esac
}

case "$cmd" in
  status)
    read_info
    if [ "$info_rc" != 0 ]; then
      if why="$(info_busy)"; then
        echo "VM        : $VAB_VM"; echo "Auth ($profile) : UNREACHABLE - $why"; exit 13
      fi
      echo "$info" >&2; vab_die "showvminfo failed"
    fi
    state="$(echo "$info" | sed -n 's/^VMState="\(.*\)"$/\1/p')"
    ga="$(echo "$info" | sed -n 's/^GuestAdditionsRunLevel=\(.*\)$/\1/p')"
    echo "VM        : $VAB_VM"; echo "Power     : $state"; echo "Additions : run level $ga"
    # Starting up is not off: 13 tells a polling caller to wait, 10 to start the VM.
    case "$state" in starting|restoring) echo "Auth ($profile) : UNREACHABLE - the VM is $state"; exit 13 ;; esac
    # Between the start and "starting", 7.2.24 says "poweroff" for up to 30 s, with a SessionName.
    session="$(echo "$info" | sed -n 's/^SessionName="\(.*\)"$/\1/p')"
    case "$state:$session" in *:) ;; poweroff:*|saved:*|aborted:*) echo "Auth ($profile) : UNREACHABLE - the VM is starting, or open in VirtualBox ($session)"; exit 13 ;; esac
    [ "$state" = "running" ] || exit 10
    # Before the first login. A secret that cannot be read ends the script here with 1; it is
    # not reported as a failed login (11).
    vab_load_auth "$profile"
    if [ "$VAB_GUEST_OS" = "windows" ]; then who=(--wait-stdout -- 'C:\Windows\System32\whoami.exe'); else who=(--wait-stdout -- /usr/bin/id -un); fi
    vab_status_limit
    rc=0; out="$(vbox_guest run "${who[@]}" 2>&1)" || rc=$?
    if [ "$rc" = 0 ]; then
      echo "Auth ($profile) : OK ($out)"
      if [ "$VAB_GUEST_OS" = "windows" ]; then
        # One more guest call, after the login has worked. Whatever it returns, status stays 0.
        rc=0; out="$(vbox_guest run --wait-stdout -- 'C:\Windows\System32\tasklist.exe' /fo csv /nh /fi 'IMAGENAME eq explorer.exe' 2>&1)" || rc=$?
        if [ "$rc" = 0 ]; then echo "Session   : $(printf '%s\n' "$out" | vab_session_from_tasklist)"
        elif vab_timed_out "$rc"; then echo "Session   : unknown (tasklist in the guest did not answer within $limit s)"
        else echo "Session   : unknown (tasklist in the guest failed: $(printf '%s' "$out" | tr '\n' ' '))"; fi
      fi
    elif vab_timed_out "$rc"; then
      echo "Auth ($profile) : UNREACHABLE - guest did not answer within $limit s (VM_AGENT_BRIDGE_STATUS_TIMEOUT)"; exit 13
    elif grep -Eqi "$not_ready" <<<"$out"; then
      echo "Auth ($profile) : UNREACHABLE - $out"; exit 13
    # No text at all: seen once while Windows was starting.
    elif [ "$rc" = 1 ] && [ -z "$out" ]; then echo "Auth ($profile) : UNREACHABLE - VBoxManage ended with 1 and gave no reason"; exit 13
    # 11 tells the caller not to try again, so only a refused login gives it.
    elif grep -Eqi "$login_refused" <<<"$out"; then echo "Auth ($profile) : FAILED - $out"; exit 11
    else echo "Auth ($profile) : UNKNOWN - VBoxManage exit $rc: $out"; full_hint "$out"; exit 1; fi ;;
  push)  [ ${#args[@]} -eq 2 ] || vab_die "usage: push <hostPath> <guestPath>"
         require_running; vab_load_auth "$profile"
         sep=/; [ "$VAB_GUEST_OS" != "windows" ] || sep='\'
         dest="$(copy_dest "${args[0]}" "${args[1]}" "$sep" 0)"
         make_guest_dir "$(parent_dir "$dest" "$sep")"
         rc=0; copy_file copyto "${args[0]}" "$dest" || rc=$?
         if [ "$rc" != 0 ] && grep -q 'already exists and is a directory' <<<"$copy_out"; then
           dest="$(copy_dest "${args[0]}" "$dest" "$sep" 1)"; copy_or_die copyto "${args[0]}" "$dest"   # a folder such as /srv/my.dir
         elif [ "$rc" != 0 ]; then echo "$copy_out" >&2; echo "vm-agent-bridge: push ${args[0]} -> $dest failed" >&2; exit "$rc"; fi
         echo "pushed ${args[0]} -> $dest" ;;
  pull)  [ ${#args[@]} -eq 2 ] || vab_die "usage: pull <guestPath> <hostPath>"
         require_running; vab_load_auth "$profile"
         is_dir=0; [ ! -d "${args[1]}" ] || is_dir=1
         dest="$(copy_dest "${args[0]}" "${args[1]}" / "$is_dir")"
         mkdir -p "$(dirname "$dest")"
         copy_or_die copyfrom "${args[0]}" "$dest"; echo "pulled ${args[0]} -> $dest" ;;
  run)   [ ${#args[@]} -eq 1 ] || vab_die "usage: run <guestScript> [--no-wait]"
         require_running; vab_load_auth "$profile"
         run_args "${args[0]}"
         # Only "start" returns at once; "run" waits for the end of the program even without --wait-*.
         if [ "$no_wait" = 1 ]; then ra=(start "${ra[@]}"); else ra=(run --wait-stdout --wait-stderr "${ra[@]}"); fi
         rc=0; guest_stream "${ra[@]}" || rc=$?
         [ "$rc" = 0 ] || full_hint "$err"
         # 1 is VBoxManage's own error: a guest code of 1 arrives as 33.
         if [ "$rc" = 1 ] && grep -Eqi "$login_refused" <<<"$err"; then exit 11; fi
         if [ "$rc" = 1 ] && grep -Eqi "$not_ready" <<<"$err"; then exit 13; fi
         exit "$(run_code "$rc")" ;;
  reboot)
    require_running
    # Through the Guest Additions, without a login, and the guest shuts down cleanly. Not every
    # version has it; then a program in the guest does it, with the rights of the profile.
    if ! plain="$("$vbox" controlvm "$VAB_VM" reboot 2>&1)"; then
      vab_load_auth "$profile"
      if [ "$VAB_GUEST_OS" = "windows" ]; then ra=(-- 'C:\Windows\System32\shutdown.exe' /r /t 5)   # time for "run" to report its exit code
      else ra=(-- /bin/sh -c 'systemctl reboot || reboot'); fi
      rc=0; out="$(vbox_guest run "${ra[@]}" 2>&1)" || rc=$?
      if [ "$rc" != 0 ]; then
        printf '%s\n' "$plain" "$out" >&2; echo "vm-agent-bridge: reboot failed" >&2
        if grep -Eqi "$login_refused" <<<"$out"; then exit 11; fi
        if grep -Eqi "$not_ready" <<<"$out"; then exit 13; fi
        exit 1
      fi
    fi
    echo 'reboot requested. Poll "status": it exits 13 while the guest is down, then 0 again.' ;;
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
    # The third file replaces any log of an earlier job with this name. If the copy fails, the job
    # stops here, before anything runs.
    vab_job_marker "$host_log"
    copy_or_die copyto "$host_script" "$guest_script"
    copy_or_die copyto "$host_launcher" "$guest_launcher"
    copy_or_die copyto "$host_log" "$guest_log"
    run_args "$guest_launcher"
    # The launcher ends with "echo RC=...", so it returns 0 whatever the script returned.
    run_rc=0; guest_stream run --wait-stdout --wait-stderr "${ra[@]}" || run_rc=$?
    no_result=1; if [ "$run_rc" = 1 ] && grep -Eqi "$not_ready" <<<"$err"; then no_result=13; fi
    rm -f "$host_log"
    copy_or_die copyfrom "$guest_log" "$host_log"
    echo "---- $leaf (guest log: $guest_log, host copy: $host_log) ----"
    vab_job_result "$host_log" "$run_rc" "$no_result" ;;
  raw)   [ ${#args[@]} -ge 1 ] || vab_die "usage: raw <guestcontrol-subcommand> [args...]"
         vab_load_auth "$profile"
         vbox_guest "${args[0]}" "${args[@]:1}" ;;
  *) vab_die "unknown verb '$cmd'" ;;
esac
