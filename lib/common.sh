#!/usr/bin/env bash
# Shared helpers for the vm-agent-bridge shell backends. Source this file.
# Requires: jq. Secrets come from the OS store (macOS Keychain or Secret Service via secret-tool).
# Nothing in here echoes a password. Keep it that way.

vab_die() { echo "vm-agent-bridge: $*" >&2; exit 1; }

vab_config_path() {
  if [ -n "${VM_AGENT_BRIDGE_CONFIG:-}" ]; then echo "$VM_AGENT_BRIDGE_CONFIG"; return; fi
  echo "${XDG_CONFIG_HOME:-$HOME/.config}/vm-agent-bridge/config.json"
}

vab_load_config() {
  command -v jq >/dev/null 2>&1 || vab_die "jq is required (brew install jq / apt install jq)"
  VAB_CONFIG="$(vab_config_path)"
  [ -f "$VAB_CONFIG" ] || vab_die "config not found at '$VAB_CONFIG'. The user must run setup/unix/new-guest-credential.sh first."
  VAB_BACKEND="$(jq -r '.backend' "$VAB_CONFIG")"
  VAB_VM="$(jq -r '.vm' "$VAB_CONFIG")"
  VAB_GUEST_OS="$(jq -r '.guestOS // "linux"' "$VAB_CONFIG")"
  VAB_CRED_DIR="$(jq -r '.credDir // ""' "$VAB_CONFIG")"
  if [ "$VAB_GUEST_OS" = "windows" ]; then
    VAB_GUEST_WORK_DIR="$(jq -r '.guestWorkDir // "C:\\Users\\Public\\vm-agent-bridge"' "$VAB_CONFIG")"
  else
    VAB_GUEST_WORK_DIR="$(jq -r '.guestWorkDir // "/tmp/vm-agent-bridge"' "$VAB_CONFIG")"
  fi
  [ -n "$VAB_VM" ] && [ "$VAB_VM" != "null" ] || vab_die "config is missing 'vm'"
}

# vab_profile_field <profile> <field>
vab_profile_field() {
  local v
  v="$(jq -r --arg p "$1" --arg f "$2" '.profiles[$p][$f] // empty' "$VAB_CONFIG")"
  [ -n "$v" ] || vab_die "profile '$1' has no '$2' in $VAB_CONFIG"
  echo "$v"
}

# vab_store_lookup <store> <attribute> <ref> <what-the-user-must-run>  -> prints the secret
# attribute "profile" is a guest account, "vm-encryption" a VMware image password. They are
# different items, so a profile can never be read as an image password or the other way round.
vab_store_lookup() {
  local store="$1" attr="$2" ref="$3" fix="$4" service="vm-agent-bridge"
  case "$store" in
    keychain)
      command -v security >/dev/null 2>&1 || vab_die "'security' not found; keychain store needs macOS"
      [ "$attr" = profile ] || service="vm-agent-bridge-$attr"
      security find-generic-password -s "$service" -a "$ref" -w 2>/dev/null \
        || vab_die "keychain item '$service/$ref' not found. The user must create it with $fix"
      ;;
    secret-tool)
      command -v secret-tool >/dev/null 2>&1 || vab_die "'secret-tool' not found (apt install libsecret-tools)"
      secret-tool lookup service vm-agent-bridge "$attr" "$ref" \
        || vab_die "secret-tool item for $attr '$ref' not found. The user must create it with $fix"
      ;;
    dpapi) vab_die "credential store 'dpapi' only works on a Windows host. The user must run $fix on this host" ;;
    *) vab_die "credential store '$store' is not supported by the shell backends (use keychain or secret-tool)" ;;
  esac
}

# vab_secret <profile>  -> prints the password to stdout (capture it, never echo it)
# Call it through vab_load_auth, not directly: see there.
vab_secret() {
  local profile="$1" store ref
  store="$(vab_profile_field "$profile" store)" || return 1
  ref="$(vab_profile_field "$profile" ref)" || return 1
  vab_store_lookup "$store" profile "$ref" "setup/unix/new-guest-credential.sh --profile $profile"
}

# vab_load_vm_encryption: sets VAB_VM_PW, the password of an encrypted VMware image, when
# config.json has "vmEncryption"; otherwise leaves it empty. It is not the guest password.
# Same rule as vab_load_auth: call it as a plain command at the top level.
VAB_VM_PW=""
vab_load_vm_encryption() {
  local store ref fix="setup/unix/new-vm-encryption-credential.sh"
  VAB_VM_PW=""
  [ "$(jq -r '.vmEncryption // empty | type' "$VAB_CONFIG")" = object ] || return 0
  store="$(jq -r '.vmEncryption.store // empty' "$VAB_CONFIG")"
  ref="$(jq -r '.vmEncryption.ref // empty' "$VAB_CONFIG")"
  [ -n "$store" ] && [ -n "$ref" ] || vab_die "vmEncryption in $VAB_CONFIG needs 'store' and 'ref'. The user must run $fix"
  VAB_VM_PW="$(vab_store_lookup "$store" vm-encryption "$ref" "$fix")" || exit 1
  [ -n "$VAB_VM_PW" ] || vab_die "the stored VM encryption password is empty. The user must create it again with $fix"
}

# vab_load_auth <profile>: sets VAB_AUTH_USER and VAB_AUTH_PW, or ends the script.
# Call it as a plain command at the top level of a verb, before the first hypervisor call that
# logs in. Never call it inside "if", "||", "&&" or "$( )": bash switches "set -e" off there
# and an "exit" would only leave the subshell. That is how a secret that could not be read
# once became a login attempt with an empty password.
VAB_AUTH_USER="" VAB_AUTH_PW="" VAB_AUTH_LOADED=0
vab_load_auth() {
  VAB_AUTH_USER="$(vab_profile_field "$1" username)" || exit 1
  VAB_AUTH_PW="$(vab_secret "$1")" || exit 1
  [ -n "$VAB_AUTH_PW" ] || vab_die "the stored secret for profile '$1' is empty. The user must create it again with setup/unix/new-guest-credential.sh --profile $1"
  VAB_AUTH_LOADED=1
}
# vab_require_auth: for the functions that log in. Returns 1 when vab_load_auth has not run.
vab_require_auth() {
  [ "$VAB_AUTH_LOADED" = 1 ] && [ -n "$VAB_AUTH_PW" ] && return 0
  echo "vm-agent-bridge: internal error: credential not loaded, the hypervisor was not called" >&2; return 1
}

# vab_status_limit: for "status". Sets "limit" (seconds) and the array "bound", the command to put
# in front of a probe: coreutils timeout, or a few lines of perl that do the same. It stays empty
# without both. macOS has no timeout but ships perl, and perl comes first there: the command in
# "bound" has the guest password among its arguments, "timeout" keeps them in the process list
# until the probe ends, and the perl lines take them out at once ($0).
# --foreground: otherwise timeout moves the probe to its own process group and Ctrl-C does not
# reach it. -k 2: a probe that ignores SIGTERM gets SIGKILL 2 s later.
# Same exit codes as timeout: 124 after the limit, 137 when it took SIGKILL. A signal that ends
# perl is passed on, so that no probe stays behind.
# shellcheck disable=SC2016
vab_perl_timeout='my $limit = shift; my @cmd = @ARGV; $0 = "vm-agent-bridge: time limit"; my $pid = fork; defined $pid or exit 125;
  if (!$pid) { exec { $cmd[0] } @cmd; exit 127 }
  $SIG{ALRM} = sub {
    kill "TERM", $pid;
    for (1 .. 20) { exit 124 if waitpid($pid, 1) > 0; select undef, undef, undef, 0.1 }
    kill "KILL", $pid; waitpid $pid, 0; exit 137 };
  for my $s (qw(TERM HUP INT)) { $SIG{$s} = sub { kill $s, $pid; $SIG{$s} = "DEFAULT"; kill $s, $$ } }
  alarm $limit; waitpid $pid, 0; exit($? & 127 ? 128 + ($? & 127) : $? >> 8)'
vab_status_limit() {
  local tbin
  limit="${VM_AGENT_BRIDGE_STATUS_TIMEOUT:-45}"
  case "$limit" in *[!0-9]*|0*)
    echo "vm-agent-bridge: warning: VM_AGENT_BRIDGE_STATUS_TIMEOUT must be a whole number of seconds above 0, not '$limit'; using 45" >&2
    limit=45 ;;
  esac
  tbin="$(command -v timeout || command -v gtimeout || true)"
  if [ "$(uname -s)" = Darwin ] && command -v perl >/dev/null 2>&1; then tbin=""; fi
  if [ -n "$tbin" ]; then bound=("$tbin" --foreground -k 2 "$limit")
  elif command -v perl >/dev/null 2>&1; then bound=(perl -e "$vab_perl_timeout" "$limit"); fi
}
# vab_timed_out <exit-code>: 124 is timeout's own code, 137 means it had to use SIGKILL.
vab_timed_out() { [ ${#bound[@]} -gt 0 ] && { [ "$1" = 124 ] || [ "$1" = 137 ]; }; }

vab_guest_path() {
  if [ "$VAB_GUEST_OS" = "windows" ]; then printf '%s\\%s' "${VAB_GUEST_WORK_DIR%\\}" "$1"
  else printf '%s/%s' "${VAB_GUEST_WORK_DIR%/}" "$1"; fi
}

# Mode 700: the logs hold whatever the job printed, and other users of the host must not read it.
vab_job_dir() {
  local d; d="$(dirname "$(vab_config_path)")/jobs"
  mkdir -p "$d" && chmod 700 "$d" || vab_die "cannot make the job folder $d private (mode 700). Is it yours?"
  echo "$d"
}

# vab_check_job_script <host-script>: call it as a plain command before anything is copied.
vab_check_job_script() {
  local leaf; leaf="$(basename "$1")"
  [ -f "$1" ] && [ -r "$1" ] || vab_die "job script not found or not readable on the host: $1"
  # The launcher puts the name between quotes. The log of "x" is x.log, so a script called
  # x.log would be replaced by the empty log and "succeed" without running.
  case "$leaf" in
    *[\'\"%]*) vab_die "job script name must not contain a quote or %: $leaf" ;;
    *.log|*.LOG) vab_die "job script name must not end in .log, that is the name of its log: $leaf" ;;
  esac
}

# vab_shell_code <code>: prints the exit code a shell can pass on. Only the low 8 bits survive
# "exit", so 256 or -1073741824 (Windows) would become 0, a success. Those become 1.
vab_shell_code() {
  local n="$1" m
  m=$((n & 255)); [ "$n" = 0 ] || [ "$m" != 0 ] || m=1
  [ "$n" = "$m" ] || echo "vm-agent-bridge: the guest exit code is $n; this shell can only return $m" >&2
  echo "$m"
}

# vab_launcher_text <guest-script> <guest-log>
vab_launcher_text() {
  local script="$1" log="$2"
  if [ "$VAB_GUEST_OS" = "windows" ]; then
    # cmd.exe reads the launcher in the guest's own code page, so such a path would not be found.
    [ -z "$(printf '%s' "$script$log" | LC_ALL=C tr -d ' -~')" ] || vab_die "for a Windows guest the script name and the guest work folder must be plain ASCII: $script"
    case "${script##*.}" in
      ps1) inner="powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"$script\"" ;;
      # A cmd.exe of its own: after "call", a plain "exit 6" in the script would end the launcher too.
      cmd|bat) inner="cmd.exe /d /s /c \"\"$script\"\"" ;;
      *) vab_die "unsupported guest script extension for a Windows guest (.ps1/.cmd/.bat)" ;;
    esac
    # "echo." puts RC= on a line of its own when the script's output has no final newline.
    printf '@echo off\r\n%s > "%s" 2>&1\r\nset "vab_rc=%%ERRORLEVEL%%"\r\necho.>> "%s"\r\necho RC=%%vab_rc%% >> "%s"\r\n' "$inner" "$log" "$log" "$log"
  else
    # The job script runs with the interpreter named on its first line; without a #! line,
    # with /bin/sh. The interpreter is called explicitly, so the script needs no execute bit and
    # a noexec /tmp does not matter. (Before this the launcher always used /bin/sh, which is
    # dash on Debian and Ubuntu, and a "#!/bin/bash" script failed there with a syntax error.)
    local q="'"
    printf '#!/bin/sh\n'
    printf 'i=$(sed -n %s1s/^#![[:space:]]*//p%s %s%s%s | tr -d %s\\r%s)\n' "$q" "$q" "$q" "$script" "$q" "$q" "$q"
    printf '${i:-/bin/sh} %s%s%s > %s%s%s 2>&1\n' "$q" "$script" "$q" "$q" "$log" "$q"
    # RC= needs a line of its own. Output that does not end with a newline would otherwise give
    # "outputRC=0", and a job that worked was reported as failed.
    printf 'r=$?\n'
    printf '[ "$(tail -c 1 %s%s%s | wc -l)" -eq 1 ] || echo >> %s%s%s\n' "$q" "$log" "$q" "$q" "$log" "$q"
    printf 'echo RC=$r >> %s%s%s\n' "$q" "$log" "$q"
  fi
}

vab_launcher_ext() { if [ "$VAB_GUEST_OS" = "windows" ]; then echo ".launcher.cmd"; else echo ".launcher.sh"; fi; }

# vab_job_marker <host-file>: the text a job puts into the guest log before the launcher runs.
# The launcher overwrites it. If it is still there afterwards, the launcher never started, and the
# log of an earlier job with the same name cannot be mistaken for this run's result.
# vab_copy_dest <source> <destination> <separator> <is_dir 0|1>: a destination that is a folder or ends
# with a separator gets the name of the source.
vab_copy_dest() {
  local d="$2"
  if [ "$4" != 1 ]; then case "$d" in *[/\\]) ;; *) printf '%s\n' "$d"; return ;; esac; fi
  while :; do case "$d" in *[/\\]) d="${d%?}" ;; *) break ;; esac; done
  printf '%s%s%s\n' "$d" "$3" "${1##*[/\\]}"
}
vab_job_marker() { printf 'vm-agent-bridge: job submitted, the launcher has not written this log yet\n' > "$1"; }

# vab_job_result <host-log> <launcher-exit-code> [<code-to-use-without-RC-line>]
# Prints the log and exits with the code from its last RC= line.
vab_job_result() {
  local log="$1" run_rc="$2" fallback="${3:-1}" rc
  cat "$log"; echo "----"
  rc="$(vab_exit_code_from_log "$log")"
  if [ -z "$rc" ]; then
    echo "vm-agent-bridge: no RC= line in the log: the script did not start or did not finish (the launcher call returned $run_rc)" >&2
    exit "$fallback"
  fi
  [ "$run_rc" = 0 ] || echo "vm-agent-bridge: warning: the launcher call returned $run_rc, but the log is complete; using RC=$rc" >&2
  exit "$(vab_shell_code "$rc")"
}

# ---- "Session" line of status (Windows guests): is somebody logged on to the desktop, judged by
# explorer.exe. Information only; it never changes the exit code of status. Same texts as in
# lib/common.ps1.
# vab_session_from_process_list: stdin is the output of vmrun listProcessesInGuest,
#   "pid=1234, owner=PC\bob, cmd=C:\Windows\Explorer.EXE"
vab_session_from_process_list() {
  local l hits owners
  l="$(tr -d '\r')"
  grep -q '^pid=[0-9]' <<<"$l" || { echo 'unknown (the process list has no "pid=" lines)'; return 0; }
  hits="$(grep -Ei '^pid=[0-9]+, owner=.*, cmd="?([a-z]:\\windows\\)?explorer\.exe("|[[:space:]]|$)' <<<"$l" || true)"
  [ -n "$hits" ] || { echo 'none (no explorer.exe: nobody is logged on to the desktop)'; return 0; }
  owners="$(sed -E 's/^pid=[0-9]+, owner=(.*), cmd=.*$/\1/; s/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$hits" | grep -v '^$' | sort -u | awk 'NR>1{printf ", "}{printf "%s",$0}' || true)"
  if [ -n "$owners" ]; then echo "explorer.exe runs as $owners"; else echo 'explorer.exe runs (its owner is not shown to this account)'; fi
}
# vab_session_from_tasklist: stdin is the output of
#   tasklist /fo csv /nh /fi "IMAGENAME eq explorer.exe"  ->  "explorer.exe","5012","Console","1","123,456 K"
# Without a match tasklist prints one translated information line, so only the rows count.
vab_session_from_tasklist() {
  local s
  s="$(tr -d '\r' | sed -nE 's/^"[Ee][Xx][Pp][Ll][Oo][Rr][Ee][Rr]\.[Ee][Xx][Ee]","[0-9]+","([^"]*)","([0-9]+)".*$/\1 (#\2)/p' | sort -u | awk 'NR>1{printf ", "}{printf "%s",$0}' || true)"
  if [ -n "$s" ]; then echo "explorer.exe runs in session $s"; else echo 'none (no explorer.exe: nobody is logged on to the desktop)'; fi
}

# LC_ALL=C: BSD sed stops with "illegal byte sequence" when the output is not valid UTF-8.
vab_exit_code_from_log() { LC_ALL=C sed -n 's/^RC=\(-\{0,1\}[0-9]\{1,\}\)[[:space:]]*$/\1/p' "$1" | tail -n 1; }
