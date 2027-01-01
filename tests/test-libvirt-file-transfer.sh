#!/usr/bin/env bash
# Round-trip test for backends/libvirt/virsh-guest.sh against a stub virsh.
# No VM, no libvirt and no credential is used: the stub answers the QEMU guest agent
# commands from a temp folder on this machine. Requires: bash, jq, base64.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wrapper="$here/../backends/libvirt/virsh-guest.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/state" "$work/guest" "$work/cfg"

cat > "$work/bin/virsh" <<'STUB'
#!/usr/bin/env bash
# Stub virsh: domstate, reboot and qemu-agent-command (file and exec subset).
set -euo pipefail
state="$VAB_STUB_STATE"
case "$1" in
  domstate) if [ -n "${VAB_STUB_POWERED_OFF:-}" ]; then echo 'shut off'; elif [ "${LC_ALL:-}" != C ]; then echo 'in esecuzione'; else echo running; fi; exit 0 ;;   # a translated answer, as on a host that is not set to English
  reboot) exit 0 ;;
  qemu-agent-command) [ -z "${VAB_STUB_AGENT_DOWN:-}" ] || { echo 'error: Guest agent is not responding' >&2; exit 1; } ;;
  *) echo "stub virsh: unsupported $1" >&2; exit 1 ;;
esac
# A guest that went down during the job: silent, or (VAB_STUB_BACK) up again after the reboot.
[ ! -e "$state/down" ] || { echo 'error: Guest agent is not responding' >&2; exit 1; }
json="$3"
# libvirt 12.0.0 does this.
if LC_ALL=C grep -q '[^ -~]' <<<"$json"; then echo 'error: internal error: failed to parse JSON: invalid utf-8 string' >&2; exit 1; fi
cmd="$(jq -r '.execute' <<<"$json")"
case "$cmd" in
  guest-ping) echo '{"return":{}}' ;;
  guest-file-open)
    path="$(jq -r '.arguments.path' <<<"$json")"; mode="$(jq -r '.arguments.mode' <<<"$json")"
    n="$(( $(cat "$state/next" 2>/dev/null || echo 1000) + 1 ))"; echo "$n" > "$state/next"
    echo "$path" > "$state/h$n.path"; echo 0 > "$state/h$n.off"
    case "$mode" in w*) : > "$path" ;; esac
    echo "{\"return\":$n}" ;;
  guest-file-write)
    h="$(jq -r '.arguments.handle' <<<"$json")"
    jq -r '.arguments."buf-b64"' <<<"$json" | base64 -d >> "$(cat "$state/h$h.path")"
    echo '{"return":{"count":0,"eof":false}}' ;;
  guest-file-read)
    h="$(jq -r '.arguments.handle' <<<"$json")"; count="$(jq -r '.arguments.count' <<<"$json")"
    path="$(cat "$state/h$h.path")"; off="$(cat "$state/h$h.off")"; size="$(wc -c < "$path")"
    # head closes the pipe early on purpose; do not let pipefail turn that into a failure.
    b64="$(set +o pipefail; tail -c +"$((off + 1))" "$path" | head -c "$count" | base64 | tr -d '\n')"
    off="$((off + count))"; echo "$off" > "$state/h$h.off"
    eof=false; [ "$off" -ge "$size" ] && eof=true
    jq -nc --arg b "$b64" --argjson e "$eof" '{return:{"buf-b64":$b,eof:$e}}' ;;
  guest-file-close) echo '{"return":{}}' ;;
  guest-exec)
    path="$(jq -r '.arguments.path' <<<"$json")"
    # Refuse to start the launcher, but still allow the mkdir before it.
    if [ -n "${VAB_STUB_EXEC_FAIL:-}" ] && [ "$path" = /bin/sh ]; then echo 'error: stub refuses guest-exec' >&2; exit 1; fi
    argv=(); while IFS= read -r one; do argv+=("$one"); done < <(jq -r '.arguments.arg[]' <<<"$json")
    n="$(( $(cat "$state/next" 2>/dev/null || echo 1000) + 1 ))"; echo "$n" > "$state/next"
    rc=0; "$path" "${argv[@]}" > "$state/p$n.out" 2> "$state/p$n.err" || rc=$?
    [ -z "${VAB_STUB_RC:-}" ] || rc="$VAB_STUB_RC"
    echo "$rc" > "$state/p$n.rc"
    echo "{\"return\":{\"pid\":$n}}" ;;
  guest-exec-status)
    pid="$(jq -r '.arguments.pid' <<<"$json")"
    # Only a launcher (not the mkdir before it) meets the reboot; its script writes "started".
    drop_rc() { grep -v '^RC=' "$VAB_STUB_GUEST/reboot.log" > "$state/t" || true; cat "$state/t" > "$VAB_STUB_GUEST/reboot.log"; }
    if [ -n "${VAB_STUB_REBOOT:-}" ] && [ -e "$state/started" ]; then
      rm -f "$state/started"
      case "$VAB_STUB_REBOOT" in
        silent) : > "$state/down"; echo 'error: Guest agent is not responding' >&2; exit 1 ;;
        back)   rm -f "$VAB_STUB_GUEST"/*; echo "error: internal error: unable to execute QEMU agent command 'guest-exec-status': PID $pid does not exist" >&2; exit 1 ;;
        killed) drop_rc
                (sleep 2; : > "$state/down") >/dev/null 2>&1 & echo '{"return":{"exited":true,"signal":15}}'; exit 0 ;;
        survives) drop_rc; echo '{"return":{"exited":true,"signal":9}}'; exit 0 ;;
      esac
    fi
    jq -nc --argjson rc "$(cat "$state/p$pid.rc")" --arg o "$(base64 < "$state/p$pid.out" | tr -d '\n')" \
      --arg e "$(base64 < "$state/p$pid.err" | tr -d '\n')" \
      '{return:{exited:true,exitcode:$rc,"out-data":$o,"err-data":$e}}' ;;
  *) echo "stub virsh: unsupported agent command $cmd" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/virsh"

cat > "$work/cfg/config.json" <<EOF
{ "backend": "libvirt", "vm": "stub-domain", "guestOS": "linux",
  "guestWorkDir": "$work/guest", "credDir": "", "profiles": {} }
EOF
export PATH="$work/bin:$PATH" VAB_STUB_STATE="$work/state" VM_AGENT_BRIDGE_CONFIG="$work/cfg/config.json"

fail() { echo "FAIL: $*" >&2; exit 1; }
roundtrip() {  # roundtrip <label> <hostFile>
  "$wrapper" push "$2" "$work/guest/in.bin" >/dev/null
  cmp -s "$2" "$work/guest/in.bin" || fail "$1: pushed file differs from the source"
  "$wrapper" pull "$work/guest/in.bin" "$work/back.bin" >/dev/null
  cmp -s "$2" "$work/back.bin" || fail "$1: pulled file differs from the source"
}

"$wrapper" status >/dev/null || fail 'status against the stub'
rc=0; VAB_STUB_AGENT_DOWN=1 "$wrapper" status >/dev/null 2>&1 || rc=$?
[ "$rc" = 13 ] || fail "status with a silent agent exits $rc, expected 13"
echo 'PASS: status exits 0 with the agent up and 13 with a silent agent.'

printf 'hello\n' > "$work/small.txt";            roundtrip 'small text' "$work/small.txt"
: > "$work/empty.bin";                           roundtrip 'empty file' "$work/empty.bin"
head -c 49152 /dev/urandom > "$work/one.bin";    roundtrip 'exactly one chunk (49152 bytes)' "$work/one.bin"
head -c 200001 /dev/urandom > "$work/multi.bin"; roundtrip 'several chunks, odd tail' "$work/multi.bin"
ko="$(printf '\355\225\234 x.txt')"   # a Korean syllable and a space
"$wrapper" push "$work/small.txt" "$work/guest/$ko" >/dev/null || fail 'push to a name that is not ASCII'
"$wrapper" pull "$work/guest/$ko" "$work/ko.txt" >/dev/null || fail 'pull of a name that is not ASCII'
cmp -s "$work/small.txt" "$work/ko.txt" && [ -f "$work/guest/$ko" ] || fail 'a name that is not ASCII: the file differs'
echo 'PASS: push and pull with a file name that is not ASCII.'
echo 'PASS: push and pull round-trip (empty, small, one chunk, several chunks).'

cat > "$work/hello-job.sh" <<'EOF'
echo "job says hi"
exit 7
EOF
rc=0; out="$("$wrapper" job "$work/hello-job.sh")" || rc=$?
[ "$rc" = 7 ] || fail "job exit code is $rc, expected 7"
case "$out" in *"job says hi"*) ;; *) fail 'job output was not returned' ;; esac
echo 'PASS: job pushes the script, runs it and returns its output and exit code.'

# The job script's first line picks its interpreter. /bin/sh is dash on Debian and Ubuntu, so
# an array, which is bash only, fails there unless the #!/bin/bash line is honoured.
printf '#!/bin/bash\nwords=(bash array works)\necho "${words[*]}"\nexit 6\n' > "$work/bashism.sh"
rc=0; out="$("$wrapper" job "$work/bashism.sh")" || rc=$?
[ "$rc" = 6 ] || fail "job with a #!/bin/bash script exits $rc, expected 6: $out"
case "$out" in *"bash array works"*) ;; *) fail "bash script output missing: $out" ;; esac
printf '#!/usr/bin/env bash\r\n[[ -n "$BASH_VERSION" ]] && echo env-bash-crlf-ok\r\n' > "$work/envbash.sh"
out="$("$wrapper" job "$work/envbash.sh")" || true
case "$out" in *"env-bash-crlf-ok"*) ;; *) fail "#!/usr/bin/env bash with a CRLF first line was not honoured: $out" ;; esac
printf 'echo "no shebang: ${BASH_VERSION:-plain-sh}"\n' > "$work/plain.sh"
out="$("$wrapper" job "$work/plain.sh")" || fail 'job without a #! line'
# On macOS /bin/sh is bash itself under another name, so nothing can be told apart there.
if [ -z "$(/bin/sh -c 'echo "${BASH_VERSION:-}"')" ]; then
  case "$out" in *"no shebang: plain-sh"*) ;; *) fail "a script without #! should run with /bin/sh: $out" ;; esac
fi
echo 'PASS: job runs a script with the interpreter on its first line, and with /bin/sh without one.'

# A guest that is off or silent must end the call, with the right code. Before the fix "job"
# waited forever here, so every call is wrapped in timeout (124 = it hung).
for verb in "job $work/hello-job.sh" "push $work/small.txt $work/guest/x" "pull $work/guest/in.bin $work/y" "run $work/guest/hello-job.sh" reboot; do
  rc=0; VAB_STUB_POWERED_OFF=1 timeout 20 "$wrapper" $verb >/dev/null 2>&1 || rc=$?
  [ "$rc" = 10 ] || fail "'$verb' on a powered-off guest exits $rc, expected 10"
done
rc=0; VAB_STUB_AGENT_DOWN=1 timeout 20 "$wrapper" job "$work/hello-job.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" != 124 ] && [ "$rc" != 0 ] || fail "job with a silent agent exits $rc (124 means it hung)"
rc=0; VAB_STUB_AGENT_DOWN=1 timeout 20 "$wrapper" run "$work/guest/hello-job.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 13 ] || fail "run with a silent agent exits $rc, expected 13"
echo 'PASS: a powered-off guest gives 10 and a silent agent ends the call instead of hanging.'

# A launcher that never starts must not hand back the log of an earlier job with the same name.
printf '#!/bin/sh\necho old-run-output\nexit 7\n' > "$work/stale.sh"
rc=0; "$wrapper" job "$work/stale.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 7 ] || fail "the first run of stale.sh exits $rc, expected 7"
rc=0; out="$(VAB_STUB_EXEC_FAIL=1 timeout 20 "$wrapper" job "$work/stale.sh" 2>&1)" || rc=$?
[ "$rc" = 1 ] || fail "job whose launcher cannot start exits $rc, expected 1"
case "$out" in *old-run-output*|*RC=7*) fail "the old log was reported as this run's result: $out" ;; esac
case "$out" in *"stub refuses guest-exec"*) ;; *) fail "the reason is missing from the output: $out" ;; esac
echo 'PASS: job does not report the log of an earlier run when the launcher cannot start.'

# The guest goes down while the job runs: 13. A launcher killed in a guest that stays up: 1.
export VAB_STUB_GUEST="$work/guest"
printf 'echo before-reboot; : > "%s/started"\n' "$work/state" > "$work/reboot.sh"
for c in silent:13 back:13 killed:13 survives:1; do
  rm -f "$work/state/down" "$work/state/started"
  rc=0; out="$(VAB_STUB_REBOOT="${c%:*}" timeout 30 "$wrapper" job "$work/reboot.sh" 2>&1)" || rc=$?
  [ "$rc" = "${c#*:}" ] || fail "job, guest reboot (${c%:*}) exits $rc, expected ${c#*:}: $out"
done
rm -f "$work/state/down"
rc=0; "$wrapper" pull "$work/guest/no-such-file" "$work/y" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] || fail "pull of a missing file exits $rc, expected 1"
echo 'PASS: job returns 13 when the guest goes down during the run, 1 when only the launcher was killed.'

# Output without a final newline must not swallow the RC= line. A NUL at the end counts as that.
for c in "printf no-newline:0" "printf no-newline; exit 5:5" "printf 'a\\000'; exit 3:3" "exit 4:4" "echo x; exit 2:2"; do
  printf '%s\n' "${c%:*}" > "$work/nonl.sh"
  rc=0; out="$("$wrapper" job "$work/nonl.sh" 2>&1 | tr -d '\000'; exit "${PIPESTATUS[0]}")" || rc=$?
  [ "$rc" = "${c##*:}" ] || fail "job '${c%:*}' exits $rc, expected ${c##*:}: $out"
done
echo 'PASS: job finds the exit code when the output does not end with a newline.'

# Things that must be refused before the guest is touched.
echo precious > "$work/guest/keep.txt"
rc=0; "$wrapper" push "$work/no-such-file" "$work/guest/keep.txt" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && [ "$(cat "$work/guest/keep.txt")" = precious ] || fail "push of a missing host file exits $rc or emptied the guest file"
printf 'exit 3\n' | tee "$work/x.log" > "$work/it's.sh"
for f in x.log "it's.sh" no-such.sh; do
  rc=0; out="$("$wrapper" job "$work/$f" 2>&1)" || rc=$?
  [ "$rc" = 1 ] && [ ! -e "$work/guest/$f" ] || fail "job '$f' exits $rc, expected 1 and nothing copied: $out"
done
rc=0; out="$("$wrapper" status --profile 2>&1)" || rc=$?
[ "$rc" = 1 ] && [ -n "$out" ] || fail "--profile without a value: exit $rc, output '$out'"
echo 'PASS: a missing host file and unusable script names are refused before anything is copied.'

# "exit" keeps 8 bits: a failure must not turn into 0.
for c in 256:1 -1073741824:1 -1073741819:5 259:3 7:7 0:0; do
  printf 'x\nRC=0\nRC=%s\n' "${c%:*}" > "$work/log.txt"
  rc=0; (. "$here/../lib/common.sh"; vab_job_result "$work/log.txt" 0) >/dev/null 2>&1 || rc=$?
  [ "$rc" = "${c#*:}" ] || fail "RC=${c%:*} in the log gives $rc, expected ${c#*:}"
  rc=0; VAB_STUB_RC="${c%:*}" "$wrapper" run "$work/guest/plain.sh" >/dev/null 2>&1 || rc=$?
  [ "$rc" = "${c#*:}" ] || fail "run with guest exit code ${c%:*} gives $rc, expected ${c#*:}"
done
echo 'PASS: a guest exit code above 255 or below 0 is never reported as success.'
