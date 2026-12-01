# Known issues

## 1. `vmrun snapshot` fails on a RUNNING encrypted VM

Symptom:

```
Error: Authentication for encrypted virtual machine failed
```

Applies to VMware Workstation with an encrypted VMX (`vmx.encryptionType = "partial"`)
even when the `-vp` password is correct.

Evidence:

- The same password works for `vmrun -vp <pw> getGuestIPAddress <vmx>` and
  `vmrun -vp <pw> listSnapshots <vmx>`.
- `vmrun -vp <pw> suspend <vmx>` succeeds.
- `vmrun -vp <pw> snapshot <vmx> <name>` succeeds **while the VM is suspended**
  and fails **while the VM is running**.
- A wrong password fails all of the above with `Cannot open VM ... Incorrect password`.

Workaround (verified):

```powershell
$vmx = 'C:\Virtual Machines\Windows 11\Windows 11.vmx'
$vmrun = 'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe'
$cred = Import-Clixml "$env:LOCALAPPDATA\vm-agent-bridge\creds\vmware-vm-encryption.cred"
$vp = $cred.GetNetworkCredential().Password

& $vmrun -T ws -vp $vp suspend $vmx
Start-Sleep -Seconds 6
& $vmrun -T ws -vp $vp snapshot $vmx "<snapshot-name>"
& $vmrun -T ws -vp $vp start $vmx gui
$vp = $null
```

Do not conclude that the password is wrong from the snapshot error alone. Verify it
with `listSnapshots` first.

## 2. `checkToolsState` is a poor authentication probe

`checkToolsState` requires the guest to be running and reports tools state, not the
`-vp` result. Use `listSnapshots` to validate an encryption password: it authenticates
against the VMX and works whether the VM is powered off, suspended, or running.

`New-VmEncryptionCredential.ps1` now verifies the candidate password with
`listSnapshots` **before** overwriting the stored credential, and backs up the previous
file as `vmware-vm-encryption.cred.bak`.

## 3. `deleteSnapshot` may report an error but still delete

While the VM is suspended, `vmrun deleteSnapshot` can return:

```
Error: Cannot read the virtual machine configuration file
```

The snapshot may nevertheless be removed. Confirm with `listSnapshots` before retrying.

## 4. DPAPI credential file hashes are not stable

Exporting the same VM encryption password again produces a different DPAPI ciphertext,
so the `.cred` file SHA-256 changes even when the password is identical. Do not infer
"the password was changed" from a hash difference; compare the decrypted secrets in
memory (never print them) or simply test authentication.
