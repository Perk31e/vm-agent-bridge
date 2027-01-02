#!/usr/bin/env bash
# vm-agent-bridge backend for UTM on macOS, using utmctl and the QEMU guest agent.
# Verbs: status | push <host> <guest> | pull <guest> <host> | run <guestScript> [--no-wait] | reboot
#        job <hostScript> | raw <utmctl verb> [args...]   (the VM is put in after the verb)
#
# Credential model: NONE. The guest agent runs as root inside the guest. macOS asks the user once
# whether the calling program may control UTM. Profiles in config.json are ignored.
# "vm" in config.json is the name or the UUID of the VM in UTM. Requires: UTM, jq.
# Needs the QEMU backend of UTM and qemu-guest-agent in the guest. utmctl opens UTM when it is not
# running, and it does not work over SSH or before somebody has logged in on the Mac.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/common.sh
. "$here/../../lib/common.sh"

no_wait=0 args=()
cmd="${1:-}"; shift || true
if [ "$cmd" = raw ]; then args=("$@"); set --; fi   # raw: every word belongs to utmctl
while [ $# -gt 0 ]; do
  case "$1" in --no-wait) no_wait=1; shift ;; --profile) [ $# -ge 2 ] || vab_die "--profile needs a value"; shift 2 ;; *) args+=("$1"); shift ;; esac
done
[ -n "$cmd" ] || vab_die "usage: $(basename "$0") <status|push|pull|run|reboot|job|raw> ..."
vab_load_config
[ "$VAB_BACKEND" = utm ] || echo "warning: config backend is '$VAB_BACKEND', using utm wrapper" >&2
if [ -n "${UTMCTL:-}" ]; then utmctl="$UTMCTL"
elif command -v utmctl >/dev/null 2>&1; then utmctl="$(command -v utmctl)"
elif [ -x /Applications/UTM.app/Contents/MacOS/utmctl ]; then utmctl=/Applications/UTM.app/Contents/MacOS/utmctl
else vab_die "utmctl not found; set UTMCTL"; fi

tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT
err="$tmpd/err"; : > "$err"
bound=()
utm() { ${bound[@]+"${bound[@]}"} "$utmctl" "$@"; }

# utmctl ends with 1 for each of its own errors, and its texts are in the language of the Mac. Only
# this prefix is fixed. It tells an error of utmctl from a guest program that ended with 1.
utm_error() { LC_ALL=C grep -aq 'Error from event: ' "$err"; }
# The VM state decides about 10 before any guest call, so no text has to be read for it.
# Sets "state". Ends the script with 1 when UTM does not know the VM or may not be controlled.
vm_state() {
  local rc=0
  state="$(utm status "$VAB_VM" 2>"$err")" || rc=$?
  [ "$rc" != 0 ] || return 0
  cat "$err" >&2
  if vab_timed_out "$rc"; then echo "vm-agent-bridge: UTM did not answer within $limit s. Is a permission window open on the Mac?" >&2; exit 13; fi
  vab_die "utmctl cannot query the VM '$VAB_VM' (its message is above). Check 'vm' in $VAB_CONFIG, and System Settings > Privacy & Security > Automation"
}
require_running() {
  vm_state
  case "$state" in
    started) ;;
    starting|resuming) echo "vm-agent-bridge: VM '$VAB_VM' is $state" >&2; exit 13 ;;
    *) echo "vm-agent-bridge: VM '$VAB_VM' is not running (state: $state)" >&2; exit 10 ;;
  esac
}
# A frozen agent makes utmctl give up by itself after about 10 s.
agent_answers() {
  if [ "$VAB_GUEST_OS" = windows ]; then utm exec "$VAB_VM" --cmd 'C:\Windows\System32\cmd.exe' /c exit 0 </dev/null >/dev/null 2>&1
  else utm exec "$VAB_VM" --cmd /bin/sh -c : </dev/null >/dev/null 2>&1; fi
}
# agent_goes_away <tries>: 0 when the agent stops answering.
agent_goes_away() { local n=0; while [ "$n" -lt "$1" ]; do agent_answers || return 0; sleep 1; n=$((n + 1)); done; return 1; }

# guest_exec <path> [args...]: prints stdout and stderr and returns the exit code of the program.
# 13 when the agent cannot be reached, 1 when it answers but refuses to start the program.
guest_exec() {
  local rc=0
  utm exec "$VAB_VM" --cmd "$@" </dev/null 2>"$err" || rc=$?
  cat "$err" >&2
  [ "$rc" != 0 ] && utm_error || return "$rc"
  # The agent was restarted meanwhile. It answers again, but the program is gone.
  if LC_ALL=C grep -aq 'PID .*does not exist' "$err"; then
    echo "vm-agent-bridge: the guest agent was restarted while the program was running; its result is lost" >&2; return 13
  fi
  agent_answers && return 1
  echo "vm-agent-bridge: the guest agent does not answer" >&2; return 13
}
# guest_start <path> [args...]: for --no-wait. utmctl always waits, but the guest program runs on
# without it, so it is left in the background.
guest_start() {
  local pid rc=0 n=0
  nohup "$utmctl" exec "$VAB_VM" --cmd "$@" </dev/null >/dev/null 2>"$err" & pid=$!
  while [ "$n" -lt 10 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.2; n=$((n + 1)); done
  if kill -0 "$pid" 2>/dev/null; then echo "started; the program runs on in the guest"; return 0; fi
  wait "$pid" || rc=$?
  if [ "$rc" != 0 ] && utm_error; then cat "$err" >&2; agent_answers && return 1; return 13; fi
  echo "started; the program has already ended with exit code $rc"
}
file_failed() {
  cat "$err" >&2
  if agent_answers; then echo "vm-agent-bridge: $1 failed in the guest" >&2; return 1; fi
  echo "vm-agent-bridge: guest agent stopped answering: $1 failed" >&2; return 13
}
guest_write_file() {  # guest_write_file <hostPath> <guestPath>
  [ -f "$1" ] && [ -r "$1" ] || { echo "vm-agent-bridge: not found or not readable on the host: $1" >&2; return 1; }
  # The agent makes new files with mode 666, so every guest user could change a script before root
  # runs it. Made here first, a new file gets 644. An existing one keeps its mode.
  # shellcheck disable=SC2016
  [ "$VAB_GUEST_OS" = windows ] || utm exec "$VAB_VM" --cmd /bin/sh -c 'umask 022; [ -e "$0" ] || : > "$0"' "$2" </dev/null >/dev/null 2>&1 || true
  utm file push "$VAB_VM" "$2" < "$1" >/dev/null 2>"$err" || { file_failed "writing '$2'"; return; }
}
guest_read_file() {  # guest_read_file <guestPath> <hostPath>
  # First to a temporary file: a failed pull must not empty the file on the host.
  utm file pull "$VAB_VM" "$1" </dev/null > "$tmpd/pull" 2>"$err" || { file_failed "reading '$1'"; return; }
  cat "$tmpd/pull" > "$2" || return 1
}
# Sets the array "ia". cmd.exe does not run a .ps1: it asks Windows to open it.
interp() {
  if [ "$VAB_GUEST_OS" != "windows" ]; then ia=(/bin/sh "$1"); return; fi
  case "$1" in
    *.[Pp][Ss]1) ia=('C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -ExecutionPolicy Bypass -File "$1") ;;
    *) ia=('C:\Windows\System32\cmd.exe' /c "$1") ;;
  esac
}

case "$cmd" in
  status)
    echo "VM        : $VAB_VM"
    vab_status_limit
    vm_state; echo "Power     : $state"
    case "$state" in started|starting|resuming) ;; *) exit 10 ;; esac
    # 13, not 11: this backend has no credential.
    if agent_answers; then echo "Agent     : responding"; else echo "Agent     : NOT responding (still starting, or qemu-guest-agent is missing in the guest)"; exit 13; fi
    echo "Auth      : n/a (guest agent runs as root; access controlled by macOS, Automation permission)" ;;
  push)  [ ${#args[@]} -eq 2 ] || vab_die "usage: push <hostPath> <guestPath>"; require_running
         sep=/; [ "$VAB_GUEST_OS" != "windows" ] || sep='\'
         dest="$(vab_copy_dest "${args[0]}" "${args[1]}" "$sep" 0)"; guest_write_file "${args[0]}" "$dest"; echo "pushed ${args[0]} -> $dest" ;;
  pull)  [ ${#args[@]} -eq 2 ] || vab_die "usage: pull <guestPath> <hostPath>"; require_running
         is_dir=0; [ ! -d "${args[1]}" ] || is_dir=1
         dest="$(vab_copy_dest "${args[0]}" "${args[1]}" / "$is_dir")"; guest_read_file "${args[0]}" "$dest"; echo "pulled ${args[0]} -> $dest" ;;
  run)   [ ${#args[@]} -eq 1 ] || vab_die "usage: run <guestScript> [--no-wait]"; require_running; interp "${args[0]}"
         if [ "$no_wait" = 1 ]; then guest_start "${ia[@]}"; else guest_exec "${ia[@]}"; fi ;;
  reboot)
    require_running
    rc=0
    if [ "$VAB_GUEST_OS" = windows ]; then guest_exec 'C:\Windows\System32\shutdown.exe' /r /t 0 || rc=$?
    else guest_exec /bin/sh -c 'systemctl reboot || shutdown -r now || reboot' || rc=$?; fi
    # The agent can go down before it has answered, so 13 alone is no failure.
    [ "$rc" = 0 ] || [ "$rc" = 13 ] || { echo "vm-agent-bridge: the guest refused to reboot" >&2; exit "$rc"; }
    # Wait until it is down: "status" right after the request would still give 0.
    if agent_goes_away 60; then echo 'reboot started, the guest is down. Poll "status" until it ends with 0.'
    elif [ "$rc" = 0 ]; then echo "WARN: the guest accepted the reboot, but its agent still answers after 60 s. Check the uptime in the guest." >&2
    else exit "$rc"; fi ;;
  job)
    [ ${#args[@]} -eq 1 ] || vab_die "usage: job <hostScript>"
    vab_check_job_script "${args[0]}"
    require_running
    host_script="$(cd "$(dirname "${args[0]}")" && pwd)/$(basename "${args[0]}")"; leaf="$(basename "$host_script")"; base="${leaf%.*}"
    job_dir="$(vab_job_dir)"; host_log="$job_dir/$base.log"
    guest_script="$(vab_guest_path "$leaf")"; guest_launcher="$(vab_guest_path "$base$(vab_launcher_ext)")"; guest_log="$(vab_guest_path "$base.log")"
    if [ "$VAB_GUEST_OS" = "windows" ]; then guest_exec 'C:\Windows\System32\cmd.exe' /c "mkdir $VAB_GUEST_WORK_DIR" >/dev/null 2>&1 || true
    else guest_exec /bin/mkdir -p "$VAB_GUEST_WORK_DIR" >/dev/null 2>&1 || true; fi
    host_launcher="$job_dir/$base$(vab_launcher_ext)"; vab_launcher_text "$guest_script" "$guest_log" > "$host_launcher"
    guest_write_file "$host_script" "$guest_script"; guest_write_file "$host_launcher" "$guest_launcher"
    # Replace any log of an earlier job with this name. If this write fails, "set -e" stops
    # the job here, before anything runs.
    vab_job_marker "$host_log"; guest_write_file "$host_log" "$guest_log"
    # The launcher ends with "echo RC=...", so it returns 0 whatever the script returned.
    interp "$guest_launcher"; run_rc=0; run_err="$(guest_exec "${ia[@]}" 2>&1 >/dev/null)" || run_rc=$?
    [ "$run_rc" = 0 ] || [ -z "$run_err" ] || printf '%s\n' "$run_err" >&2
    # The guest can go down while the job runs: the agent is silent (13), the shutdown killed the
    # launcher just before that, or the log cannot be read.
    read_rc=0; guest_read_file "$guest_log" "$host_log" || read_rc=$?
    fallback=1
    if [ "$run_rc" = 13 ] || [ "$read_rc" = 13 ]; then fallback=13
    elif [ "$run_rc" != 0 ] && [ -z "$(vab_exit_code_from_log "$host_log")" ] && agent_goes_away 5; then fallback=13; fi
    if [ "$read_rc" != 0 ]; then
      echo "vm-agent-bridge: no result for $leaf: its log could not be read back (the launcher call returned $run_rc)" >&2
      exit "$fallback"
    fi
    echo "---- $leaf (guest log: $guest_log, host copy: $host_log) ----"
    vab_job_result "$host_log" "$run_rc" "$fallback" ;;
  raw)
    [ ${#args[@]} -ge 1 ] || vab_die "usage: raw <utmctl verb> [args...], for example: raw start"
    words=1
    case "${args[0]}" in
      list|version) utm "${args[@]}"; exit ;;
      file|usb|snapshot) words=2; [ ${#args[@]} -ge 2 ] || vab_die "usage: raw ${args[0]} <verb> [args...]" ;;
      stop) case " ${args[*]} " in *" --request "*) ;; *) echo 'WARN: "stop" without --request cuts the power of the VM. Use: raw stop --request' >&2 ;; esac ;;
    esac
    utm "${args[@]:0:$words}" "$VAB_VM" ${args[@]+"${args[@]:$words}"} ;;
  *) vab_die "unknown verb '$cmd'" ;;
esac
