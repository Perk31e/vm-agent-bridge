#!/usr/bin/env bash
# Store the password of an ENCRYPTED VMware image for vm-agent-bridge on macOS or Linux.
# It is separate from the guest account. RUN THIS YOURSELF, never through an AI agent.
# Needed only when vmrun says "A password is required for this operation".
# Run new-guest-credential.sh first: this script changes an existing config.json.
#
#   1. Asks for the image password (typed once, not shown).
#   2. Checks it with "vmrun listSnapshots" BEFORE anything is stored. That call opens the
#      encrypted image whether the VM is off, suspended or running. A rejected password leaves
#      the stored one and config.json as they were.
#   3. Stores it in the OS secret store, apart from the guest profiles:
#        macOS  -> Keychain, service "vm-agent-bridge-vm-encryption"
#        Linux  -> Secret Service (secret-tool), attribute "vm-encryption"
#      under a name of its own for each VM path, so two encrypted VMs do not share one item.
#   4. Writes the non-secret reference "vmEncryption" into config.json. vmrun-guest.sh then
#      passes -vp to every vmrun call.
#   5. Verifies through the wrapper: raw listSnapshots --profile <profile>.
#
# Usage:
#   new-vm-encryption-credential.sh [--profile user] [--skip-verify]
#
# Status: run with the real vmrun and secret-tool on a Linux host (Workstation 26.5) against an
# encrypted VM that was powered off: a wrong password is refused, the right one is stored and the
# wrapper opens the image with it. Also run on macOS: Fusion 13.6.4 and the real Keychain.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
# shellcheck source=../../lib/common.sh
. "$repo_root/lib/common.sh"

profile="user" skip_verify=0
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) [ $# -ge 2 ] || vab_die "--profile needs a value"; profile="$2"; shift 2 ;;
    --skip-verify) skip_verify=1; shift ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) vab_die "unknown option: $1" ;;
  esac
done
[[ "$profile" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || vab_die "--profile must match [A-Za-z0-9_-]{1,32}"

vab_load_config
[ "$VAB_BACKEND" = "vmware" ] || vab_die "configured backend is '$VAB_BACKEND', not vmware"

# Same lookup order and host type as backends/vmware/vmrun-guest.sh, so the check uses the
# vmrun the wrapper will use afterwards.
if [ -n "${VMRUN:-}" ]; then vmrun="$VMRUN"
elif command -v vmrun >/dev/null 2>&1; then vmrun="$(command -v vmrun)"
elif [ -x "/Applications/VMware Fusion.app/Contents/Public/vmrun" ]; then vmrun="/Applications/VMware Fusion.app/Contents/Public/vmrun"
else vab_die "vmrun not found; cannot check the VM encryption password. Set VMRUN"; fi
os="$(uname -s)"
host_type="ws"; [ "$os" = "Darwin" ] && host_type="fusion"
if [ "$os" = "Darwin" ]; then
  command -v security >/dev/null 2>&1 || vab_die "'security' not found"
  store="keychain"
else
  command -v secret-tool >/dev/null 2>&1 || vab_die "'secret-tool' not found (apt install libsecret-tools)"
  store="secret-tool"
fi
# One item per VM: the name carries a checksum of the VM path from config.json. With one fixed
# name, the setup for a second encrypted VM replaced the password of the first.
ref="vmware-vm-encryption-$(printf '%s' "$VAB_VM" | cksum | cut -d' ' -f1)"
# Before the prompt: without the file vmrun fails whatever is typed, and that is not a wrong password.
[ -f "$VAB_VM" ] || vab_die "the VM file in $VAB_CONFIG does not exist: $VAB_VM. Nothing was asked, stored or changed"

# A VM that is not encrypted opens with any password, so the check below would prove nothing.
# The made-up password keeps vmrun from asking: without -vp it asks on the terminal itself
# (/dev/tty, so </dev/null does not stop it), and the right answer typed there looked like "not encrypted".
if "$vmrun" -T "$host_type" -vp "vab-made-up-$RANDOM$RANDOM" listSnapshots "$VAB_VM" </dev/null >/dev/null 2>&1; then
  vab_die "VMware opens this VM with a made-up password, so it is not encrypted: $VAB_VM. Nothing was asked, stored or changed. This script does not encrypt the VM. Do that first in VMware (settings of the VM, Encryption or Access Control), or go on without this script"
fi

echo
echo "vm-agent-bridge VM encryption credential setup"
echo "  VM      : $VAB_VM"
echo

# IFS= keeps spaces at the start or end of the password.
IFS= read -r -s -p "Encrypted virtual machine password (not the GUEST password): " pw; echo
[ -n "$pw" ] || vab_die "empty password; nothing stored"

# vmrun has no other way to take the password than its command line, here as in the wrapper.
rc=0; probe="$("$vmrun" -T "$host_type" -vp "$pw" listSnapshots "$VAB_VM" 2>&1)" || rc=$?
if [ "$rc" != 0 ]; then
  unset pw
  printf '%s\n' "$probe" | grep -v -e '^\[AppLoader\]' -e '^An up-to-date "libaio"' >&2 || true
  vab_die "vmrun could not open the VM with this password (vmrun returned $rc, its message is above: a wrong password, or another problem with the VM); nothing was stored or changed"
fi

if [ "$store" = "keychain" ]; then
  # The password is given as an argument: it was needed here first, for the check above, so
  # the prompt of "security" cannot be used. Visible in the process list for this one call.
  security add-generic-password -U -s "vm-agent-bridge-vm-encryption" -a "$ref" \
    -l "vm-agent-bridge/$ref" -j "encrypted image $VAB_VM" -w "$pw"
else
  printf '%s' "$pw" | secret-tool store --label="vm-agent-bridge/$ref" service vm-agent-bridge vm-encryption "$ref"
fi
unset pw
echo "Stored the VM encryption password in the OS secret store."

tmp="$(mktemp)"
jq --arg s "$store" --arg r "$ref" '.vmEncryption={store:$s, ref:$r}' "$VAB_CONFIG" > "$tmp" && mv "$tmp" "$VAB_CONFIG"
chmod 600 "$VAB_CONFIG"
echo "Updated config $VAB_CONFIG (no secrets inside)"
echo "The VMware wrapper now passes -vp as well as the guest -gu/-gp credential."

[ "$skip_verify" = 1 ] && { echo "Skipping verification."; exit 0; }
wrapper="$repo_root/backends/vmware/vmrun-guest.sh"
echo
echo "Verifying with: $wrapper raw listSnapshots --profile $profile"
if "$wrapper" raw listSnapshots --profile "$profile"; then
  echo; echo "Done. The wrapper opened the encrypted image with the stored password."
  echo "The guest login of profile '$profile' was not checked: run the wrapper's status with the VM running."
  echo "NOTE: a snapshot of a RUNNING encrypted VM fails with an authentication error."
  echo "      Suspend the VM first; see docs/known-issues.md, section 1."
else
  echo; echo "The password was stored, but verification through the wrapper FAILED." >&2
  echo "Check that profile '$profile' exists (new-guest-credential.sh) and the VMware state." >&2
  exit 3
fi
