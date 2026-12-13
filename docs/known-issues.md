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

### 5a. Live observations (VMware Workstation 17.6.2, Windows 11 guest, 2026-12-02)

`checkToolsState` did not track the guest agent. It kept printing `running` with exit code 0
while the VMware Tools service was stopped (90 s), while the guest rebooted, and while the guest
sat on a bugcheck screen. `vmware.log` recorded `Tools: Changing running status: 1 => 0` during
the same periods. So on this setup the `SKIPPED` branch (tools state not `running`) is not reached
once Tools has been running, and an absent agent shows up only at the next probe:

```
Auth (p) : FAILED - Error: VMware Tools are not running in the guest      (about 70 s, exit 11)
```

That was reported as `11`, a credential failure, although nothing was wrong with the credential.
`status` now maps this vmrun message to `Auth (p) : UNREACHABLE - ...` and exit `13`.

The same message also appeared for a guest that was up: after the Tools service restarted
normally and again after a revert to a snapshot, `listProcessesInGuest` kept failing with it while
`job` (`runProgramInGuest`) succeeded with `RC=0`. The host was short of memory (0.4-0.8 GB free of
16 GB) and a successful `status` took 65 s. The process-list probe appears to run into vmrun's own
wait limit before the wrapper's; that cause is an inference, not something that was measured.

Consequences for callers:

- A working `job` is the proof that the guest is usable. Do not block on `status` alone when the
  host is loaded.
- Exit `13` is "the guest agent did not answer this probe". It is not proof that the guest is down.
- Not verified against a live guest: the `11` to `13` mapping was checked with a stub `vmrun`
  (six scenarios), because the VM was in use.
- Open: the probe is heavier than it needs to be. A cheaper authenticated call would be less
  sensitive to load; it has not been tried.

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

Correction, same day: the bugcheck is not limited to boots with a debugger connected. One boot
with `debug on` and **no** host debugger (no `kd`, no serial pipe, no KDNET session) ended in
`0x124` (NMI error source) about 80 s after a soft reset, with the host at 0.4-0.8 GB free
memory. Six earlier boots without a debugger had been clean. Treat a single failed boot of a
debug-enabled guest on this kind of host as this known problem, not as a new finding, and keep
reboots to a minimum while the host is loaded.

## 8. `Auth: OK` does not mean somebody is logged on in the guest

The wrapper runs guest programs with `vmrun runProgramInGuest -gu <user> -gp <pw>` and never
passes `-interactive` or `-activeWindow`. That works at the Windows logon screen: `status`
(`Auth: OK`), `job`, `push`, `pull` and ordinary diagnostic scripts all succeeded on a guest
where nobody had logged on since boot (Windows 11 guest, reported 2026-12-04). So `Auth: OK`
proves that guest operations authenticate. It says nothing about an interactive session.

Work that is tied to a user session still needs one. Observed on the same guest:

- Scheduled tasks registered with `LogonType=Interactive` stayed `Ready` and did not start
  until the user logged on.
- `wsl -l -v` and other WSL calls failed with `Wsl/E_ACCESSDENIED` before logon although
  `WslService` was running, 20 minutes after boot as well as right after it. On the same boot,
  without a restart, they succeeded once the user had logged on. This was seen twice.

Why WSL refused was not isolated (user profile, per-user distribution registration under
`HKCU\...\Lxss`, or the calling context), and running the same work from a task that does not
need a logon (S4U, or "run whether user is logged on or not") was not tried. Do not read this as
"WSL always needs an interactive logon".

What to do with it:

- The bridge does not configure automatic logon and does not store a guest password in the
  guest. Do not add either to the wrapper or to `config.json`.
- If a workload has to survive a reboot unattended and depends on a session, there are two
  ways out: make it session-independent, or enable automatic logon on that one VM. Automatic
  logon is acceptable only on an isolated, disposable analysis VM; the user enters the password
  inside the guest (for example with Sysinternals Autologon), and every snapshot taken afterwards
  contains it.
- Verify with a real reboot: a console session of the expected user exists and the workload
  actually progresses. A registry value alone is not proof.
- Automatic logon fixes the missing session and nothing else. On a second VM a WSL
  `CreateVm/ERROR_TIMEOUT` remained after logon and went away only after raising
  `kernelBootTimeout` and `distributionStartTimeout` in `.wslconfig`.
