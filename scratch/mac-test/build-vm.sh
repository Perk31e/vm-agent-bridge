#!/bin/bash
# Build a small disposable Ubuntu 24.04 ARM64 VM for VMware Fusion 13 on Apple silicon.
# Usage: build-vm.sh <noble-server-cloudimg-arm64.img> <new empty VM folder>
# No installer: cloud-init makes the account on the first start. The guest password is random,
# made here, and kept only in <VM folder>/guest-password (mode 600). It is never printed.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
img="$1" vm="$2" name=vab-mac-ubuntu gib=8
lib="/Applications/VMware Fusion.app/Contents/Library"
[ -x "$lib/vmware-vdiskmanager" ] || { echo "VMware Fusion not found" >&2; exit 1; }
[ ! -e "$vm" ] || { echo "$vm exists already" >&2; exit 1; }
want=988fa609ca9078ab9374d7574adb0c86ff108340a1afd24e1131018dcf9fb6c5
[ "$(shasum -a 256 "$img" | cut -d' ' -f1)" = "$want" ] || { echo "image checksum differs" >&2; exit 1; }
umask 077
mkdir -p "$vm/seed"
python3 -I "$here/qcow2raw.py" "$img" "$vm/flat.raw" "$gib"
sectors=$((gib * 1024 * 1024 * 2))
cat > "$vm/flat.vmdk" <<D
# Disk DescriptorFile
version=1
CID=fffffffe
parentCID=ffffffff
createType="monolithicFlat"
RW $sectors FLAT "flat.raw" 0
ddb.virtualHWVersion = "20"
ddb.adapterType = "lsilogic"
ddb.geometry.cylinders = "$((sectors / 255 / 63))"
ddb.geometry.heads = "255"
ddb.geometry.sectors = "63"
D
"$lib/vmware-vdiskmanager" -r "$vm/flat.vmdk" -t 0 "$vm/disk.vmdk"
rm -f "$vm/flat.raw" "$vm/flat.vmdk"
pw="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | dd bs=1 count=20 2>/dev/null || true)"
[ "${#pw}" = 20 ] || { echo "no password made" >&2; exit 1; }
printf '%s' "$pw" > "$vm/guest-password"
printf 'instance-id: %s-1\nlocal-hostname: %s\n' "$name" "$name" > "$vm/seed/meta-data"
cat > "$vm/seed/user-data" <<D
#cloud-config
users:
  - name: vabtest
    gecos: vm-agent-bridge test
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: "$pw"
ssh_pwauth: false
package_update: false
package_upgrade: false
runcmd:
  - [systemctl, disable, --now, apt-daily.timer, apt-daily-upgrade.timer, unattended-upgrades.service]
  - [systemctl, enable, --now, open-vm-tools.service]
D
hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$vm/seed.iso" "$vm/seed"
rm -rf "$vm/seed"
cat > "$vm/$name.vmx" <<D
.encoding = "UTF-8"
config.version = "8"
virtualHW.version = "20"
displayName = "$name"
guestOS = "arm-ubuntu-64"
firmware = "efi"
memsize = "1536"
numvcpus = "2"
pciBridge0.present = "TRUE"
pciBridge4.present = "TRUE"
pciBridge4.virtualDev = "pcieRootPort"
pciBridge4.functions = "8"
pciBridge5.present = "TRUE"
pciBridge5.virtualDev = "pcieRootPort"
pciBridge5.functions = "8"
pciBridge6.present = "TRUE"
pciBridge6.virtualDev = "pcieRootPort"
pciBridge6.functions = "8"
pciBridge7.present = "TRUE"
pciBridge7.virtualDev = "pcieRootPort"
pciBridge7.functions = "8"
vmci0.present = "TRUE"
hpet0.present = "TRUE"
nvme0.present = "TRUE"
nvme0:0.present = "TRUE"
nvme0:0.fileName = "disk.vmdk"
sata0.present = "TRUE"
sata0:1.present = "TRUE"
sata0:1.deviceType = "cdrom-image"
sata0:1.fileName = "seed.iso"
ethernet0.present = "TRUE"
ethernet0.virtualDev = "e1000e"
ethernet0.connectionType = "nat"
ethernet0.addressType = "generated"
usb.present = "TRUE"
ehci.present = "TRUE"
usb_xhci.present = "TRUE"
serial0.present = "TRUE"
serial0.fileType = "file"
serial0.fileName = "serial.log"
serial0.tryNoRxLoss = "FALSE"
floppy0.present = "FALSE"
sound.present = "FALSE"
tools.syncTime = "TRUE"
uuid.action = "create"
msg.autoAnswer = "TRUE"
D
du -sh "$vm"
echo "VMX: $vm/$name.vmx"
