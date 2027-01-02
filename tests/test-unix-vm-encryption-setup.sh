#!/usr/bin/env bash
# Drives setup/unix/new-vm-encryption-credential.sh with a fake vmrun and a fake secret-tool on
# Linux. No VM, no real credential. Requires: bash, jq. The macOS Keychain path is not covered.
# The fake vmrun's answers are assumptions, as in tests/test-vmrun-stub.sh.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(uname -s)" = Linux ] || { echo "SKIP: Linux only"; exit 0; }
s="$here/../setup/unix/new-vm-encryption-credential.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
cat > "$T/bin/vmrun" <<'S'
#!/usr/bin/env bash
echo '[AppLoader] Use shipped Linux kernel AIO access library.' >&2
echo 'An up-to-date "libaio" or "libaio1" package from your system is preferred.' >&2
vp=UNSET
while :; do case "${1:-}" in -T|-gu|-gp) shift 2;; -vp) vp="$2"; shift 2;; *) break;; esac; done
echo "$1" >> "$STUB_LOG"
case "${2:-}" in *plain.vmx) echo 'Total snapshots: 0'; exit 0 ;; esac
# The real vmrun asks on the terminal when there is one and no -vp was given.
if [ "$vp" = UNSET ]; then
  { exec 3<>/dev/tty; } 2>/dev/null || { echo 'Error: A password is required for this operation'; exit 255; }
  printf 'Encrypted virtual machine password: ' >&3; IFS= read -r vp <&3
fi
want=' image pw '; case "${2:-}" in *second.vmx) want='second pw' ;; esac
[ "$vp" = "$want" ] || { echo 'Error: Incorrect password'; exit 255; }
echo 'Total snapshots: 0'
S
# store ... <attribute> <ref>: keeps stdin.  lookup service vm-agent-bridge <attribute> <ref>
cat > "$T/bin/secret-tool" <<'S'
#!/bin/sh
# One file per item name; "stored" is the last one written.
if [ "$1" = store ]; then for r; do :; done; shift; echo "$*" > "$STUB_DIR/stored.args"; cat > "$STUB_DIR/item.$r"; cp "$STUB_DIR/item.$r" "$STUB_DIR/stored"
elif [ "$4" = vm-encryption ]; then [ -f "$STUB_DIR/item.$5" ] && cat "$STUB_DIR/item.$5"
else printf dummy; fi
S
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH" VMRUN="$T/bin/vmrun" STUB_LOG="$T/log" STUB_DIR="$T"
export VM_AGENT_BRIDGE_CONFIG="$T/config.json"
fail() { echo "FAIL: $*" >&2; [ -z "${out:-}" ] || printf '%s\n' "$out" | sed 's/^/      /' >&2; exit 1; }
: > "$T/enc.vmx"
base() { jq -n --arg b "$1" --arg vm "${2:-$T/enc.vmx}" '{backend:$b,vm:$vm,guestOS:"linux",guestWorkDir:"/srv/w",credDir:"/x",
  profiles:{user:{username:"labuser",store:"secret-tool",ref:"user"}}}' > "$VM_AGENT_BRIDGE_CONFIG"; }
run() { : > "$STUB_LOG"; rc=0; out="$("$s" "$@" 2>&1)" || rc=$?; }

base vmware; before="$(cat "$VM_AGENT_BRIDGE_CONFIG")"
run <<<'wrong'
[ "$rc" != 0 ] || fail "a rejected password was accepted"
[ ! -e "$T/stored" ] || fail "a rejected password was stored"
[ "$(cat "$VM_AGENT_BRIDGE_CONFIG")" = "$before" ] || fail "config.json changed after a rejected password"
grep -q 'Incorrect password' <<<"$out" || fail "vmrun's message is not shown"
! grep -q -e AppLoader -e libaio <<<"$out" || fail "vmrun's two-line [AppLoader] note is shown as an error"
run <<<''
[ "$rc" = 1 ] && [ "$(wc -l < "$STUB_LOG")" = 1 ] && [ ! -e "$T/stored" ] || fail "an empty password: exit $rc, or vmrun was called with it, or something was stored"
echo "PASS: a rejected or empty password stores nothing and leaves config.json alone."

run <<<' image pw '
[ "$rc" = 0 ] || fail "setup exits $rc"
[ "$(cat "$T/stored")" = ' image pw ' ] || fail "the stored password is not exactly what was typed"
ref="vmware-vm-encryption-$(printf '%s' "$T/enc.vmx" | cksum | cut -d' ' -f1)"
grep -q "vm-encryption $ref\$" "$T/stored.args" || fail "stored under the wrong attributes: $(cat "$T/stored.args")"
! grep -q 'image pw' "$VM_AGENT_BRIDGE_CONFIG" || fail "the password is in config.json"
! grep -q 'image pw' <<<"$out" || fail "the password was printed"
[ "$(jq -c .vmEncryption "$VM_AGENT_BRIDGE_CONFIG")" = "{\"store\":\"secret-tool\",\"ref\":\"$ref\"}" ] || fail "vmEncryption is $(jq -c .vmEncryption "$VM_AGENT_BRIDGE_CONFIG")"
[ "$(jq -c 'del(.vmEncryption)' "$VM_AGENT_BRIDGE_CONFIG")" = "$(jq -c . <<<"$before")" ] || fail "other config values changed"
[ "$(stat -c %a "$VM_AGENT_BRIDGE_CONFIG")" = 600 ] || fail "config.json is not mode 600"
[ "$(tr '\n' ' ' < "$STUB_LOG")" = 'listSnapshots listSnapshots listSnapshots ' ] || fail "expected one call with a made-up password, one check and one verification, got: $(tr '\n' ' ' < "$STUB_LOG")"
grep -q '^Done\.' <<<"$out" || fail "no verification through the wrapper"
echo "PASS: an accepted password is stored as typed, referenced in config.json and verified through the wrapper."

run <<<'wrong'
[ "$rc" != 0 ] && [ "$(cat "$T/stored")" = ' image pw ' ] || fail "a rejected password replaced the stored one"
echo "PASS: a rejected password does not replace a stored one."

base vmware "$T/missing.vmx"; run <<<' image pw '
[ "$rc" = 1 ] && [ ! -s "$STUB_LOG" ] && grep -q 'does not exist' <<<"$out" || fail "a missing VM file: exit $rc, or vmrun was called"
echo "PASS: a missing VM file stops before the password is asked."

: > "$T/plain.vmx"; base vmware "$T/plain.vmx"; rm -f "$T/stored"; before="$(cat "$VM_AGENT_BRIDGE_CONFIG")"; run <<<'anything'
[ "$rc" = 1 ] && grep -q 'not encrypted' <<<"$out" && [ ! -e "$T/stored" ] && [ "$(cat "$VM_AGENT_BRIDGE_CONFIG")" = "$before" ] || fail "a VM that is not encrypted: exit $rc, or something was stored or changed"
echo "PASS: a VM that is not encrypted is refused, whatever password would be typed."

# On a real terminal vmrun must not get to ask for the password itself: typed there, the right
# password made an encrypted VM look like one that is not encrypted (seen with Fusion 13.6.4).
if command -v python3 >/dev/null 2>&1; then
  base vmware; rm -f "$T/stored"; : > "$STUB_LOG"; rc=0
  out="$(python3 - "$s" <<'P'
import os, pty, select, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
seen, sent = b'', False
while select.select([fd], [], [], 20)[0]:
    try: data = os.read(fd, 4096)
    except OSError: break
    if not data: break
    seen += data
    if not sent and b'machine password' in seen:
        os.write(fd, b' image pw \n'); sent = True
else:
    os.kill(pid, 9)
sys.stdout.write(seen.decode(errors='replace'))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) & 255)
P
)" || rc=$?
  [ "$rc" = 0 ] && [ "$(cat "$T/stored" 2>/dev/null)" = ' image pw ' ] || fail "on a terminal: exit $rc, or the password was not stored"
  ! grep -q 'machine password: ' <<<"$out" || fail "vmrun asked for the password itself"
  echo "PASS: on a terminal only the setup script asks for the password."
else echo "SKIP: terminal test (python3 not found)"; fi

# A second encrypted VM with its own config and another password (the fake vmrun accepts
# "second pw" for a .vmx named second.vmx). The first VM must still open afterwards.
base vmware; run --skip-verify <<<' image pw '; [ "$rc" = 0 ] || fail "setup for the first VM exits $rc"
first_cfg="$VM_AGENT_BRIDGE_CONFIG"; : > "$T/second.vmx"
export VM_AGENT_BRIDGE_CONFIG="$T/config2.json"; base vmware "$T/second.vmx"
run --skip-verify <<<'second pw'
[ "$rc" = 0 ] || fail "setup for a second VM exits $rc"
[ "$(jq -r .vmEncryption.ref "$VM_AGENT_BRIDGE_CONFIG")" != "$ref" ] || fail "two VMs share one stored item"
export VM_AGENT_BRIDGE_CONFIG="$first_cfg"
: > "$STUB_LOG"; rc=0; out="$("$here/../backends/vmware/vmrun-guest.sh" raw listSnapshots 2>&1)" || rc=$?
[ "$rc" = 0 ] || fail "the first VM no longer opens after the setup of a second one (exit $rc)"
echo "PASS: a second encrypted VM gets its own stored password; the first one still opens."

base virtualbox; run <<<' image pw '
[ "$rc" = 1 ] && [ ! -s "$STUB_LOG" ] || fail "a non-VMware config was accepted (exit $rc)"
rm -f "$VM_AGENT_BRIDGE_CONFIG"; run <<<' image pw '
[ "$rc" = 1 ] && [ ! -e "$VM_AGENT_BRIDGE_CONFIG" ] || fail "a missing config was accepted or created (exit $rc)"
echo "PASS: refuses a config of another backend and a missing config."
