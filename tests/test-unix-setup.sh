#!/usr/bin/env bash
# Drives setup/unix/new-guest-credential.sh with a fake secret-tool on Linux. No VM, no real
# credential. Requires: bash, jq. The macOS Keychain path is not covered.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(uname -s)" = Linux ] || { echo "SKIP: Linux only"; exit 0; }
s="$here/../setup/unix/new-guest-credential.sh"
# Not under /tmp: the setup refuses a credential directory there.
T="$(mktemp -d "$HOME/.vab-test.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
printf '#!/bin/sh\n[ "$1" = store ] && cat > "%s/stored"\n' "$T" > "$T/bin/secret-tool"; chmod +x "$T/bin/secret-tool"
export PATH="$T/bin:$PATH" VM_AGENT_BRIDGE_CONFIG="$T/config.json"
fail() { echo "FAIL: $*" >&2; exit 1; }
setup() { "$s" --vm v --cred-dir "$T/creds" --skip-verify "$@" >/dev/null 2>&1; }

printf 'bob\n pw with spaces \n pw with spaces \n' | setup --backend vmware || fail "setup exits $?"
[ "$(cat "$T/stored")" = ' pw with spaces ' ] || fail "the stored password lost its outer spaces"
! grep -q 'pw with' "$T/config.json" || fail "the password is in config.json"
rm -f "$T/stored"
printf 'bob\none\ntwo\n' | setup --backend vmware && fail "different passwords were accepted"
[ ! -e "$T/stored" ] || fail "a mistyped password was stored"
echo "PASS: the password is stored exactly as typed, and not when the two entries differ."

user() { jq -r .profiles.user.username "$T/config.json"; }
printf '\npw\npw\n' | setup --backend vmware; [ "$(user)" = bob ] || fail "the stored user name was not offered: $(user)"
printf '\npw\npw\n' | setup --backend vmware --user-name eve; [ "$(user)" = eve ] || fail "--user-name was ignored: $(user)"
printf 'amy\npw\npw\n' | setup --backend vmware --user-name eve; [ "$(user)" = amy ] || fail "a typed name did not win: $(user)"
printf '\npw\npw\n' | setup --backend vmware --vm other && fail "the name of another VM was offered"
echo "PASS: the user name is offered again for the same VM, and a typed name wins."

wd() { jq -r .guestWorkDir "$T/config.json"; }
setup --backend libvirt --guest-work-dir /srv/w; setup --backend libvirt; [ "$(wd)" = /srv/w ] || fail "a configured work folder was lost: $(wd)"
setup --backend libvirt --guest-os windows; [ "$(wd)" = 'C:\Users\Public\vm-agent-bridge' ] || fail "a Windows guest got the work folder $(wd)"
echo "PASS: the guest work folder is kept, but not across a change of the guest OS."
