#!/usr/bin/env bash
# macOS only: setup/unix/new-guest-credential.sh with the real "security" tool, then a wrapper that
# reads the password back. The hypervisor is a fake vmrun; the password is a dummy.
# It uses a keychain of its own, but makes that one the default while it runs. So it only starts
# when VAB_TEST_KEYCHAIN=1 is set. Requires: bash, jq, expect (part of macOS).
set -uo pipefail
[ "$(uname -s)" = Darwin ] || { echo "SKIP: macOS only"; exit 0; }
[ "${VAB_TEST_KEYCHAIN:-}" = 1 ] || { echo "SKIP: changes the default keychain while it runs; set VAB_TEST_KEYCHAIN=1"; exit 0; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
# Not under $TMPDIR: the setup refuses a credential directory there.
T="$(mktemp -d "$HOME/.vab-test.XXXXXX")"
kc="$T/test.keychain-db"
old_default="$(security default-keychain -d user | sed 's/^[[:space:]]*"//; s/"$//')"
old_list=(); while IFS= read -r l; do old_list+=("$l"); done < <(security list-keychains -d user | sed 's/^[[:space:]]*"//; s/"$//')
cleanup() {
  [ -z "$old_default" ] || security default-keychain -d user -s "$old_default"
  security list-keychains -d user -s ${old_list[@]+"${old_list[@]}"}
  security delete-keychain "$kc" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT
security create-keychain -p test "$kc" && security unlock-keychain -p test "$kc" || fail "no test keychain"
security list-keychains -d user -s "$kc" ${old_list[@]+"${old_list[@]}"}
security default-keychain -d user -s "$kc"

mkdir "$T/bin"
cat > "$T/bin/vmrun" <<'S'
#!/bin/bash
gp=""
while :; do case "${1:-}" in -T|-gu) shift 2 ;; -gp) gp="$2"; shift 2 ;; *) break ;; esac; done
case "$1" in
  list) echo 'Total running VMs: 1'; echo "$STUB_VM" ;;
  checkToolsState) echo running ;;
  listProcessesInGuest)
    [ "$gp" = "$STUB_PW" ] || { echo 'Error: Invalid user name or password for the guest OS'; exit 255; }
    echo 'Process list: 1' ;;
esac
S
chmod +x "$T/bin/vmrun"
export VMRUN="$T/bin/vmrun" STUB_VM="$T/vm.vmx" STUB_PW=' dummy "$x" pw ' VM_AGENT_BRIDGE_CONFIG="$T/config.json"

# "security" asks on the terminal, so expect plays the user. It types the password twice.
cat > "$T/type.exp" <<'X'
set timeout 30
spawn $env(SETUP) --backend vmware --vm $env(STUB_VM) --user-name labuser --cred-dir $env(CREDS)
expect { -nocase "password*:" {} timeout { puts "no password prompt"; exit 90 } eof { puts "ended before the prompt"; exit 91 } }
send -- "$env(STUB_PW)\r"
expect { -nocase "retype*:" {} timeout { puts "no second prompt"; exit 92 } eof { exit 93 } }
send -- "$env(STUB_PW)\r"
expect { eof {} timeout { puts "did not end"; exit 94 } }
set r [wait]; exit [lindex $r 3]
X
SETUP="$here/../setup/unix/new-guest-credential.sh" CREDS="$T/creds" expect "$T/type.exp" > "$T/out" 2>&1 \
  || { rc=$?; cat "$T/out"; fail "setup exits $rc"; }
grep -q 'Auth (user) : OK' "$T/out" || { cat "$T/out"; fail "setup did not verify the credential"; }
! grep -q 'dummy' "$T/out" "$T/config.json" || fail "the password was printed or is in config.json"
echo "PASS: setup stores the password in the Keychain and the wrapper reads it back unchanged."

rc=0; STUB_PW=other "$here/../backends/vmware/vmrun-guest.sh" status >/dev/null 2>&1 || rc=$?
[ "$rc" = 11 ] || fail "a wrong password exits $rc, expected 11"
security delete-generic-password -s vm-agent-bridge -a user "$kc" >/dev/null 2>&1
rc=0; out="$("$here/../backends/vmware/vmrun-guest.sh" status 2>&1)" || rc=$?
[ "$rc" = 1 ] && grep -q 'keychain item' <<<"$out" || fail "a missing item exits $rc: $out"
echo "PASS: a wrong password gives 11 and a missing Keychain item gives 1."
