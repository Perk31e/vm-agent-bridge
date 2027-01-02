#!/usr/bin/env bash
# vm-agent-bridge backend for libvirt/QEMU using the QEMU guest agent (virsh qemu-agent-command).
# Verbs: status | push <host> <guest> | pull <guest> <host> | run <guestScript> [--no-wait] | reboot
#        job <hostScript> | raw <json-qmp-command>
#
# Credential model: NONE. The guest agent runs as root inside the guest and libvirt authorizes the
# host user through its own policy (libvirt group / polkit). Profiles in config.json are ignored.
# Set LIBVIRT_DEFAULT_URI (e.g. qemu:///system) if needed. Requires: virsh, jq, base64.
# A non-root user's virsh talks to qemu:///session by default; a domain created with sudo or virt-manager
# lives in qemu:///system, so that variable usually has to be set.
# Verified on: Ubuntu 26.04 host (KVM, libvirt 12.0, qemu 10.2), Ubuntu 24.04 guest, qemu-guest-agent 8.2.2.
# Not verified: a Windows guest.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/common.sh
. "$here/../../lib/common.sh"

no_wait=0 args=()
cmd="${1:-}"; shift || true
while [ $# -gt 0 ]; do
  case "$1" in --no-wait) no_wait=1; shift ;; --profile) [ $# -ge 2 ] || vab_die "--profile needs a value"; shift 2 ;; *) args+=("$1"); shift ;; esac
done
[ -n "$cmd" ] || vab_die "usage: $(basename "$0") <status|push|pull|run|reboot|job|raw> ..."
vab_load_config
command -v virsh >/dev/null 2>&1 || vab_die "virsh not found"

# virsh translates its output: on a host set to Korean "domstate" does not print "running", and
# a running guest was taken for one that is off (10).
virsh() { LC_ALL=C command virsh "$@"; }
# jq -a writes every other character as \uXXXX: json-c 0.18, which libvirt uses, refuses raw UTF-8
# ("failed to parse JSON: invalid utf-8 string"), so a file name in Korean or with an umlaut failed.
qga() { local j; j="$(printf '%s' "$1" | jq -ac .)" || return 1; virsh qemu-agent-command "$VAB_VM" "$j" --timeout 30; }

# Verbs that need the guest stop here with 10 when the domain is not running, like "status".
require_running() {
  local state
  state="$(virsh domstate "$VAB_VM" 2>/dev/null || echo unknown)"
  [ "$state" = "running" ] || { echo "vm-agent-bridge: domain '$VAB_VM' is not running (state: $state)" >&2; exit 10; }
}

# guest-exec with wait; prints stdout/stderr (base64-decoded) and returns the exit code.
# Returns 13 when the agent cannot be reached, before or during the wait, and 1 when it answers
# but refuses to start the program. Every agent call is
# checked: this function is also called as "guest_exec ... || true", where "set -e" is off, and
# an unchecked failure there used to leave an empty pid and a wait loop that never ended.
guest_exec() {  # guest_exec <path> [args...]
  local path="$1"; shift
  local argjson reply pid st
  argjson="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
  reply="$(qga "$(jq -nc --arg p "$path" --argjson a "$argjson" '{execute:"guest-exec",arguments:{path:$p,arg:$a,"capture-output":true}}')" 2>&1)" \
    || { echo "vm-agent-bridge: guest agent did not accept guest-exec: $reply" >&2; agent_answers || return 13; return 1; }
  pid="$(printf '%s' "$reply" | jq -r '.return.pid // empty' 2>/dev/null || true)"
  case "$pid" in ''|*[!0-9]*) echo "vm-agent-bridge: guest-exec returned no pid: $reply" >&2; return 13 ;; esac
  [ "$no_wait" = 1 ] && { echo "started pid $pid"; return 0; }
  while :; do
    st="$(qga "$(jq -nc --argjson pid "$pid" '{execute:"guest-exec-status",arguments:{pid:$pid}}')")" \
      || { echo "vm-agent-bridge: guest agent stopped answering while waiting for pid $pid" >&2; return 13; }
    case "$(printf '%s' "$st" | jq -r '.return.exited' 2>/dev/null)" in
      true) break ;;
      false) ;;
      *) echo "vm-agent-bridge: unreadable answer while waiting for pid $pid" >&2; return 13 ;;
    esac
    sleep 1
  done
  printf '%s' "$st" | jq -r '.return."out-data" // empty' | base64 -d || true
  printf '%s' "$st" | jq -r '.return."err-data" // empty' | base64 -d >&2 || true
  # A program ended by a signal has no exitcode; report it the way a shell does.
  return "$(vab_shell_code "$(printf '%s' "$st" | jq -r '.return | .exitcode // (if .signal then 128 + .signal else 1 end)')")"
}

agent_answers() { qga '{"execute":"guest-ping"}' >/dev/null 2>&1; }
# file_failed <what>: returns 13 when the agent is silent, 1 when it answers but refused.
file_failed() {
  if agent_answers; then echo "vm-agent-bridge: $1 failed in the guest" >&2; return 1; fi
  echo "vm-agent-bridge: guest agent stopped answering: $1 failed" >&2; return 13
}

# Both file functions check every agent call themselves, so they also work after "||" or in "if",
# where "set -e" is off. They return 1 or 13, see file_failed.
guest_write_file() {  # guest_write_file <hostPath> <guestPath>
  local h
  # Before the open: that empties the guest file.
  [ -f "$1" ] && [ -r "$1" ] || { echo "vm-agent-bridge: not found or not readable on the host: $1" >&2; return 1; }
  h="$(qga "$(jq -nc --arg p "$2" '{execute:"guest-file-open",arguments:{path:$p,mode:"wb"}}')" | jq -r '.return')" \
    || { file_failed "opening '$2'"; return; }
  # The braces matter: without them the pipe binds tighter than ||, so a working
  # "base64 -w0" printed to stdout and nothing reached the loop.
  # 65536 is a multiple of 4, so every chunk is valid base64 on its own. The last chunk has
  # no trailing newline, hence the "|| [ -n ... ]".
  { base64 -w0 "$1" 2>/dev/null || base64 < "$1" | tr -d '\n'; } | fold -w 65536 | while read -r chunk || [ -n "$chunk" ]; do
    qga "$(jq -nc --argjson h "$h" --arg b "$chunk" '{execute:"guest-file-write",arguments:{handle:$h,"buf-b64":$b}}')" >/dev/null || exit 1
  done || { file_failed "writing '$2'"; return; }
  qga "$(jq -nc --argjson h "$h" '{execute:"guest-file-close",arguments:{handle:$h}}')" >/dev/null \
    || { file_failed "closing '$2'"; return; }
}
guest_read_file() {  # guest_read_file <guestPath> <hostPath>
  local h r
  h="$(qga "$(jq -nc --arg p "$1" '{execute:"guest-file-open",arguments:{path:$p,mode:"rb"}}')" | jq -r '.return')" \
    || { file_failed "opening '$1'"; return; }
  : > "$2" || return 1
  while :; do
    r="$(qga "$(jq -nc --argjson h "$h" '{execute:"guest-file-read",arguments:{handle:$h,count:65536}}')")" \
      || { file_failed "reading '$1'"; return; }
    echo "$r" | jq -r '.return."buf-b64"' | base64 -d >> "$2" || return 1
    [ "$(echo "$r" | jq -r '.return.eof')" = "true" ] && break
  done
  # Everything has been read, so a failed close does not matter.
  qga "$(jq -nc --argjson h "$h" '{execute:"guest-file-close",arguments:{handle:$h}}')" >/dev/null || true
}
# agent_goes_away: 0 when the agent stops answering within about 5 s.
agent_goes_away() { local n; for n in 1 2 3 4 5; do agent_answers || return 0; sleep 1; done; return 1; }
# Sets the array "ia" (no mapfile, to stay within bash 3.2 like the other wrappers).
# cmd.exe does not run a .ps1: it asks Windows to open it.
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
    state="$(virsh domstate "$VAB_VM" 2>/dev/null || echo unknown)"; echo "Power     : $state"
    [ "$state" = "running" ] || exit 10
    # 13, not 11: this backend has no credential, so a silent agent is never an auth failure.
    # Seen live for about 10 s while the guest reboots.
    if out="$(qga '{"execute":"guest-ping"}' 2>&1)"; then echo "Agent     : responding"; else echo "Agent     : NOT responding - $out"; exit 13; fi
    echo "Auth      : n/a (guest agent runs as root; access controlled by libvirt policy)" ;;
  push)  [ ${#args[@]} -eq 2 ] || vab_die "usage: push <hostPath> <guestPath>"; require_running; 
         sep=/; [ "$VAB_GUEST_OS" != "windows" ] || sep='\'
         dest="$(vab_copy_dest "${args[0]}" "${args[1]}" "$sep" 0)"; guest_write_file "${args[0]}" "$dest"; echo "pushed ${args[0]} -> $dest" ;;
  pull)  [ ${#args[@]} -eq 2 ] || vab_die "usage: pull <guestPath> <hostPath>"; require_running; 
         is_dir=0; [ ! -d "${args[1]}" ] || is_dir=1
         dest="$(vab_copy_dest "${args[0]}" "${args[1]}" / "$is_dir")"; guest_read_file "${args[0]}" "$dest"; echo "pulled ${args[0]} -> $dest" ;;
  run)   [ ${#args[@]} -eq 1 ] || vab_die "usage: run <guestScript> [--no-wait]"; require_running; interp "${args[0]}"; guest_exec "${ia[@]}" ;;
  reboot) require_running; virsh reboot "$VAB_VM" --mode agent && echo 'reboot requested via guest agent. Poll "status": it exits 13 while the guest is down, then 0 again.' ;;
  job)
    [ ${#args[@]} -eq 1 ] || vab_die "usage: job <hostScript>"
    vab_check_job_script "${args[0]}"
    no_wait=0   # a job always waits, as in the other wrappers; it has to read the log afterwards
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
    # The guest can go down while the job runs. Three ways it shows: the agent is silent (run_rc
    # 13), the shutdown killed the launcher just before the agent went away, or the log cannot be
    # read (agent silent, or back after the reboot with an empty /tmp).
    read_rc=0; guest_read_file "$guest_log" "$host_log" || read_rc=$?
    fallback=1
    if [ "$run_rc" = 13 ] || [ "$read_rc" = 13 ]; then fallback=13
    elif [ "$run_rc" != 0 ] && [ -z "$(vab_exit_code_from_log "$host_log")" ] && agent_goes_away; then fallback=13; fi
    if [ "$read_rc" != 0 ]; then
      echo "vm-agent-bridge: no result for $leaf: its log could not be read back (the launcher call returned $run_rc)" >&2
      exit "$fallback"
    fi
    echo "---- $leaf (guest log: $guest_log, host copy: $host_log) ----"
    # 13 when the agent went away and the log is not complete; otherwise 1.
    vab_job_result "$host_log" "$run_rc" "$fallback" ;;
  raw)   [ ${#args[@]} -eq 1 ] || vab_die "usage: raw '<json qemu-agent command>'"; qga "${args[0]}" ;;
  *) vab_die "unknown verb '$cmd'" ;;
esac
