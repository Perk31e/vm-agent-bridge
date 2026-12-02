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

## 5. `status` used to block for minutes when the guest could not answer

`vmrun list` reports a VM as running as soon as it is powered on. That says nothing about
the guest OS: it may be in Windows Recovery, sitting on a bugcheck screen, or halted at a
kernel debugger break. In those states `listProcessesInGuest` waits for the guest agent
and the old `status` verb hung for several minutes before failing.

`vmrun-guest.ps1 status` now bounds its probes (default 45 s, override with
`VM_AGENT_BRIDGE_STATUS_TIMEOUT`) and returns exit code `13`:

```
Auth (p) : SKIPPED - guest agent not running (...)        tools state is not "running"
Auth (p) : UNREACHABLE - guest agent did not answer ...   tools state stale, guest frozen
```

`13` is not a credential failure (`11`). Do not re-create credentials because of it. Look
at the VM console instead. Note that the tools state can stay `running` while the guest
is frozen at a debugger break, so only `Auth: OK` proves the guest is usable.

A guest that is merely **slow** lands on `13` too, and that is the usual false alarm:

- Measured on a host with ~1.4 GB of 16 GB free and 30 GB committed: every guest operation
  took 35-48 s, so the 45 s default intermittently reported `UNREACHABLE` for a healthy guest.
  Raising `VM_AGENT_BRIDGE_STATUS_TIMEOUT` fixed it; nothing was wrong with the VM.
- If `status` reports `UNREACHABLE` but the console shows a working desktop, check host memory
  (`Get-CimInstance Win32_OperatingSystem`, committed bytes vs RAM) before touching the guest.

The two probe failures are kept apart: if `checkToolsState` itself fails (`Cannot open VM`,
`Incorrect password`, rejected `-vp`), `status` reports `FAILED - cannot query the VM` and exits
`11`, not `13`. `13` means the VMX answered but the guest agent did not.

Other verbs (`job`, `push`, `pull`, `run`, `reboot`) are still unbounded: `reboot`
(`vmrun reset soft`) in particular does not return until the guest agent is back, so it
can block for minutes if the next boot fails. Run it in the background and poll `status`.

## 6. A bare `vmrun` call cannot query an encrypted VM

`vmrun checkToolsState <vmx>` and similar calls without `-vp` fail on an encrypted VM.
Scripts that poll the VM must go through the wrapper (`status`, `raw ...`), which injects
the encryption credential. A polling loop built on a bare `vmrun` call never sees the
guest come back.

## 7. Kernel debugger attached during boot bugchecks the guest (Hyper-V host)

Observed on VMware Workstation running on a host with Hyper-V enabled (the VM log shows
`Syncing WHP TSCs`), Windows 11 guest, 8 vCPUs, `bcdedit /debug on`:

- Host `kd` connected **while the guest boots**: the guest bugchecks within the first
  minute with `0x80 NMI_HARDWARE_FAILURE` or `0x124` (NMI error source), the NMI landing
  on an idle CPU. In `kd` this looks like a break at `nt!DbgBreakPointWithStatus` with
  `A fatal system error has occurred` above it; it is not an initial breakpoint, and `g`
  only reboots the guest into the same crash. Repeated, this ends in Windows Recovery.
  Seen with both serial (named pipe) and KDNET transports.
- Same boot with **no** host debugger connected: boots normally.
- Same boot with the debugger connected but `numproc 1`: boots normally.
- Attaching `kd` **after** the guest is up, breaking in, and resuming with `g`: works,
  repeatedly, across reboots.

Working pattern: never leave `kd`/WinDbg connected across a guest reboot. Stop the
debugger, reboot, wait for `status` to report `Auth: OK`, then attach. Always read the
bugcheck code (`.bugcheck`) before typing `g` at an unexpected break.

Also useful on a debugging/fuzzing VM: `bcdedit /set '{current}' bootstatuspolicy
IgnoreAllFailures`, so failed boots do not drop the guest into automatic repair, where
the guest agent never starts.

The sender of the NMI was not observed directly; the single-CPU result suggests the
debugger's processor-freeze NMI arriving late, but that remains an inference.
