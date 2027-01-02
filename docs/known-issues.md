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

Workaround: suspend, snapshot, start again. Go through the wrapper, which injects `-vp`
itself, so nobody has to load the credential file or hold the password in a variable:

```powershell
$wrapper = 'C:\tools\vm-agent-bridge\backends\vmware\vmrun-guest.ps1'

& $wrapper raw suspend
Start-Sleep -Seconds 6
& $wrapper raw snapshot before-test
& $wrapper raw start gui
```

`raw` inserts the VMX path after the vmrun command, so these become `suspend <vmx>`,
`snapshot <vmx> before-test` and `start <vmx> gui`. The sequence was also run once through the
wrapper (Workstation 26.5, Windows 11 guest, every file encrypted, `start nogui`).

`deleteSnapshot` while the VM runs fails with the same text. For both, the wrapper adds a hint.

Do not decrypt the credential file by hand (`Import-Clixml`, `GetNetworkCredential()`) to
build the `vmrun` command line. An agent following such a snippet would break hard rule 1 in
`PROMPT.md`.

Do not conclude that the password is wrong from the snapshot error alone. Verify it
with `listSnapshots` first.

## 2. `checkToolsState` is a poor authentication probe

`checkToolsState` requires the guest to be running and reports tools state, not the
`-vp` result. Use `listSnapshots` to validate an encryption password: it authenticates
against the VMX and works whether the VM is powered off, suspended, or running.

`New-VmEncryptionCredential.ps1` now verifies the candidate password with
`listSnapshots` **before** overwriting the stored credential, and backs up the previous
file as `vmware-vm-encryption.cred.bak`.

## 3. `deleteSnapshot` of an encrypted VM reports an error and does half of the work

Workstation 26.5 on Windows, encrypted Windows 11 VM, correct `-vp`, VM powered off or suspended:

```
Error: Cannot read the virtual machine configuration file
```

| VM | Result |
|---|---|
| Encrypted, off | error 3 of 3, half done |
| Encrypted, suspended | error 3 of 3, half done |
| Encrypted, running | `Authentication for encrypted virtual machine failed` 3 of 3, nothing changed (section 1) |
| Empty VM, not encrypted (off, suspended, running) | clean 6 of 6 |
| The same empty VM after it was encrypted, off | error 3 of 3, half done |

Half done means: `listSnapshots` no longer shows the snapshot, but its disk is not merged. The VM goes
on with `<vm>-00000N.vmdk`, and the chain grows by one file with every snapshot. `andDeleteChildren`
ends the same way (tried once). With a wrong `-vp`, or none, nothing changes.

The log of `vmrun` (`%TEMP%\vmware-<user>\vmware-vix-<pid>.log`) shows the step that fails:

```
SNAPSHOT: SnapshotConfigInfoReadEx: Unable to unlock dict from '<vm>.vmx'.
SNAPSHOT: Snapshot_Consolidate failed: Dictionary problem (6)
```

The snapshot list was written 98 ms before that line. So `vmrun` seems to remove the entry first and
then to read the encrypted configuration without the key.

A file written before the snapshot and one written after it were both intact after the next start
(checked once). Look at `listSnapshots` before you try again, and do not delete the leftover disk files
by hand: the VM still uses them.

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
is frozen at a debugger break. `Auth: OK` proves that the guest agent answered and the
credential authenticated; it does not prove that a particular guest workload is usable.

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

**VMware Tools stop in a running guest** (Workstation 26.5, Tools 13.1, Windows 11 guest; the service
was stopped on purpose). `checkToolsState` went on saying `running`, for 6 minutes in one case. What
`vmrun` did:

| the guest call | result |
|---|---|
| starts while Tools are stopped | waits about 300 s, then `The VMware Tools are not running ...` (`13`) |
| a copy is under way | ends at once with the same text (`13`), 3 of 3 |
| a guest program is running | did not return, 7 of 7 (watched for up to 400 s), even when Tools were away for only 2 s and the program ended later |

The last case is the bad one: the program ends normally in the guest and nobody hears of it. A `job`
whose script restarts the guest ends up there too. The
host's `vmware.log`, next to the `.vmx`, shows the stop within a second or so:

```
TOOLS: appName=toolbox, oldStatus=1, status=0, guestInitiated=1.
```

`run` and `job` therefore watch that file, end `vmrun` 10 s after a new line of this kind and give
`13`. Do not just repeat the call: the program may still run or may have done its work. `job` prints
where its log is in the guest; `pull` it and look for the last line, `RC=<code>`. When the log is
missing, or another version writes other lines, nothing is detected and the call waits as before.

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
- The opposite also happens (Workstation 26.5, 2027-01-01, seen once): after a resume from suspend
  `checkToolsState` printed `installed` for about two minutes after `vmware.log` had reported the
  agent as running, and the guest already ran commands. `status` therefore runs the login probe
  for `installed` too. While a guest boots, `status` can take up to the time limit before `13`.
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

## 8. `Auth: OK` does not mean an interactive Windows session exists

Observed in a disposable Windows 11 fuzzing guest after reboot:

- VMware `status` reported power running, Tools running and `Auth (pocstd): OK`. Ordinary
  `job` scripts, `push` and `pull` worked although nobody had logged on since boot.
- `wsl.exe -l -v` nevertheless failed with `Wsl/E_ACCESSDENIED` while pocstd had no
  interactive session, 20 minutes after boot as well as right after it, with `WslService`
  running. After the user logged in, on the same boot, the same WSL probe completed with
  exit 0. This was seen twice.
- Scheduled tasks registered with `LogonType=Interactive` stayed `Ready` and did not start
  until the user logged on.

VMware Tools can authenticate and execute `job` without creating the interactive session
that this WSL configuration requires (the wrapper never passes `-interactive` or
`-activeWindow` to `vmrun`). This is not a credential failure and does not mean that `status`
should become a WSL-specific health check.

Why WSL refused on that guest was not isolated (user profile, per-user distribution
registration under `HKCU\...\Lxss`, or the calling context). Do not read this as "WSL always
needs an interactive logon": a later test on a second VM shows that it does not.

S4U test on a second VM (Windows 11, WSL 3.0.5.0, reported 2026-12-14): one scheduled task
registered as S4U ran `wsl -l -v`, a command inside the distribution, and two real fuzzer runs
of 20 iterations each. It ran in session 0 with the user's profile loaded and no window.

- With the user logged on at the console: all exit codes 0, both fuzzer state counters advanced.
- After `logoff`, with no interactive session of that user and no `explorer.exe`: the same
  result.
- After a reboot on which nobody had logged on (automatic logon switched off for the test,
  console session `Conn` only, no `explorer.exe`): the same result again.

On that last boot a direct `wsl` call from `job` was made as well, as the same user and also in
session 0. Every call failed with `Wsl/Service/WSL_E_DISTRO_NOT_FOUND`: the Tools guest-operation
context did not see the user's WSL distribution, while the S4U task did.

So on that VM an interactive session is not required for WSL or for the fuzzers; the session
dependency came from the harness (Interactive tasks, visible windows), not from WSL. What
decides is the calling context: a direct `wsl` call from `job` fails without a logged-on user,
an S4U task started from `job` works.

Pattern that follows for WSL work that must survive a reboot unattended: register an S4U task
for the worker once, start it with `job` (`Start-ScheduledTask`), and read its log back with
`job` or `pull`. Do not call `wsl.exe` directly from a `job` script unless a user is logged on.

What this does not show:

- The first guest was only half tested: registering the S4U task was refused there
  (`Register-ScheduledTask`, `0x80070005`). That VM no longer has the account, so it cannot be
  repeated. The third test below explains the refusal and both errors, but on another VM.
- S4U tokens carry no network credentials, and these were short runs, not a campaign.

Third test, 2027-01-01, a disposable Hyper-V guest (Windows 11 26H2, WSL 3.0.5.0, a WSL 1
distribution), nobody logged on in any run:

- **Registering an S4U task needs an elevated process.** An elevated administrator could register
  one for the own account. An administrator with a filtered token and a standard user were refused
  with `Access is denied.`, `0x80070005`; `Interactive` tasks were accepted from the same accounts.
  For a standard account it worked only when an elevated administrator registered the task and
  passed the password of that account, and it started only after the account had the right "Log on
  as a batch job". Do not do that through the bridge: it puts a password into a script.
- `-RunLevel Limited` did not lower the rights: the S4U task of an administrator ran elevated.
- `wsl -l -v` and `uname -a` in the distribution ended with 0 through the S4U task, and on Hyper-V
  also directly from `job`.
- **Both errors come from a profile that is not loaded.** The distributions are registered under
  `HKCU\Software\Microsoft\Windows\CurrentVersion\Lxss`. A process started without loading the
  registry hive of the account gave `E_ACCESSDENIED` without elevation and
  `WSL_E_DISTRO_NOT_FOUND` with it. With the hive loaded, the same call ended with 0 (tried with
  the standard account). Task Scheduler loads the hive for an S4U task.

So the first guest fits a `job` that was not elevated and had no profile loaded. That is a
conclusion, not something seen there.

Fourth test, 2027-01-02, a disposable VMware guest (Windows 11, a WSL 1 distribution), nobody
logged on, right after a restart:

- `job` left the hive of the account unloaded, for an administrator and for a standard account
  (2 of 2 each). `HKCU` was `HKU\.DEFAULT` then, on VirtualBox too. A value that an
  administrator's `job` writes to `HKCU` lands there, not in the account.
- So `wsl` from an administrator's `job` listed only what had been imported through `job`, and gave
  `WSL_E_DISTRO_NOT_FOUND` for the distribution of the account. A standard account got
  `E_ACCESSDENIED`.
- An S4U task loaded the hive, and the distribution of the account worked. The hive was still loaded
  60 s after the task had ended, so what a `job` sees can depend on what ran before it.

WSL 2 on the same day, a disposable Hyper-V guest (Windows 11, WSL 3.0.5), nobody logged on: an
administrator could import and run a distribution both through `job` and through an S4U task, and
both saw the same list. A run of 10 minutes through the S4U task ended normally. The VM needs nested
virtualization for WSL 2 (`Set-VMProcessor -ExposeVirtualizationExtensions $true`, with the VM off).
WSL 2 on VMware and VirtualBox guests and a standard account were not tried.

`status` prints a `Session` line for a Windows guest (VMware, VirtualBox, Hyper-V):
`explorer.exe runs as <user>` or `in session <name>`, `none`, or `unknown`. It is judged by
`explorer.exe` alone, and it is information only (the exit code stays 0). It has been seen on
live VirtualBox, Hyper-V and VMware guests (on VMware only `none`, with nobody logged on).
For the logon sessions, the automatic-logon value and a WSL probe, run
`examples/check-interactive-session.ps1` through `job` before such a workload. If no
interactive session exists, stop and report it; do not try to log on through the wrapper or
repeatedly reboot. A user can configure Autologon inside a disposable guest if reboots
should recover the session automatically. The agent only checks and reports the result.
That script tells whether a session exists. It does not predict whether WSL works through an
S4U task: on the second VM there was no session and the S4U route worked.

The one Winlogon value an agent may write is `AutoAdminLogon`, to 0 and back, for a test of a
boot without logon, and only after the user has approved it for that VM. The password and its
LSA secret stay off limits in every case.

Writing the value by hand has one bad failure: an agent that is interrupted between the two
reboots leaves the VM booting without a logon, with nothing to show why. Use
`examples/autologon-test-toggle.ps1` through `job -Profile admin` instead:

- `-Action Disable` first registers a SYSTEM task that sets the value back a few minutes after
  the next startup and then removes itself, and only then writes 0. If the task cannot be
  registered, nothing is changed. The next boot is the test boot; any later boot logs on
  again, whether or not the agent is still there.
  The task cleans up only after it has verified the value; if its write fails, the marker and
  the task stay and it tries again at the next startup. The delay (default 3 minutes,
  `-RestoreDelayMinutes`) is long enough to confirm that no session appeared, not for a long
  run, and Task Scheduler can start late: confirm with `-Action Status` instead of assuming.
- `-Action Restore` writes the recorded value back and removes the task. Reboot afterwards and
  confirm that the session and the workloads returned. Exit codes: 6 the marker file is
  unreadable (nothing written), 7 the write did not take effect, 8 the value is back but the
  task could not be removed (run Restore again).
- `-Action Status` and `examples/check-interactive-session.ps1` both print the current value
  and whether a test is pending.

`-Action Disable` needs an elevated process. On VirtualBox `job -Profile admin` gives none (see
[backends.md](backends.md)), so it stops with exit code 4 and changes nothing there. `job` passes no
arguments: push the script first and use a small calling script as the job.

Verified on a disposable Windows 11 26H2 guest (VirtualBox 7.2.24), with `Disable` started from an
elevated process in the guest and a delay of 1 minute: the next boot had no desktop session
(`status` printed `Session : none`, while `status` and `job` still logged in), the task set the
value back about 2 minutes after the reboot request and removed itself, and the boot after that
logged on again. Without elevation `Disable` changed nothing (exit 4), and `Status` cannot see the
task (`restore_task=unknown`).

Also verified on a disposable Hyper-V guest (2027-01-02), where `job -Profile admin` is elevated, once
without a restart in between and once with one: `Disable` set the value to 0 and registered the task,
`Restore` set it back to 1 and removed the task and the marker. All exit codes were 0.

Limits of automatic logon:

- The bridge does not configure it and does not store a guest password in the guest. Do not
  add either to the wrapper or to `config.json`. The user enters the password inside the guest
  (for example with Sysinternals Autologon), and every snapshot taken afterwards contains it.
- The password does not belong in a command line, a `job` script or a log either. Sysinternals
  Autologon also accepts the credentials as arguments; do not use that form through the bridge.
- The other way out is to make the workload session-independent, for example an S4U task for
  the worker and a separate read-only window for watching progress. See the S4U test above for
  what has and has not been verified.
- Verify with a real reboot: a console session of the expected user exists and the workload
  actually progresses. A registry value alone is not proof.
- Reading `AutoAdminLogon` and `DefaultUserName` under Winlogon is a reasonable pre-check before
  that reboot (never print a password), but only in one direction: `AutoAdminLogon=0` explains
  why no session appeared, while `AutoAdminLogon=1` still needs the reboot. A missing
  `DefaultPassword` value does not mean the setup failed, because Sysinternals Autologon keeps
  the secret in LSA instead of that value. Seen on a second VM: `AutoAdminLogon=1`, no
  `DefaultPassword`, and the user's console session came up after one graceful reboot.
- A workload that needs the desktop shell, such as the visible fuzzer windows here, should
  also wait until `explorer.exe` runs as that user. A workload that only needs the session does
  not need this check.
- It fixes the missing session and nothing else. On a second VM a WSL
  `CreateVm/ERROR_TIMEOUT` remained after logon and went away only after raising
  `kernelBootTimeout` and `distributionStartTimeout` in `.wslconfig`.

## 9. VMware Workstation inside a Hyper-V guest: very slow, and it once reset that guest

Setup: Windows 11 Pro with Hyper-V -> Ubuntu 26.04 VM (kernel 7.0.0-56, 4 vCPU, nested
virtualization exposed, Secure Boot off) -> VMware Workstation 26.5 for Linux -> Ubuntu 24.04
guest. Microsoft does not support third-party virtualization software inside a Hyper-V VM.

**The reset.** Seen once, 2027-01-01. Not reproduced on purpose.

- `vmrun start ... nogui` returned 0 and the guest booted, but very slowly: a login prompt after
  more than 7 minutes, and the VMware Tools heartbeat came and went.
- First start: the VMware monitor stopped after about 6 minutes with
  `MONITOR PANIC: vcpu-0:VM-entry failed; VMCS valid (error code 7)`. The Ubuntu VM survived.
- Second start: about 35 s later the whole Ubuntu VM was reset. Hyper-V-Worker-Admin event
  18560 on the Windows host says the VM was reset because an unrecoverable error on a virtual
  processor caused a triple fault. The Ubuntu journal has no shutdown, panic or OOM line.

That the nested VMware guest caused the reset is an inference from the timing and from the
earlier monitor panic. A KVM guest in the same Ubuntu VM ran all the libvirt tests without
trouble.

**It can also work.** Later the same day another guest ran there for about two hours over three
starts, with no panic and no reset, and `vmrun-guest.sh` passed all its live checks (plain and
encrypted image). So the reset does not happen every time.

**The slowness.** A first boot took 8 to 13 minutes to a working login, a reboot about 13.5
minutes, one `status` about 37 s, a 300 KB `push` about 80 s, a `job` about 2 minutes. While the
guest boots, `status` gives 13 for many minutes; on a first boot it can give 11 until the account
exists. Set polling limits accordingly.

Measured while the guest ran:

- In Ubuntu: the VMware vcpu thread used one full core, nearly all of it system time. No steal,
  no I/O wait, no swapping. `vmrun` calls that do not reach the guest took 0.3 s.
- VMware used VT-x and EPT (`Monitor Mode: CPL0`), so it is not binary translation.
- On the Windows host, for the busiest virtual processor of the Ubuntu VM: 8-13 % guest run
  time, 81-89 % hypervisor run time, about 170,000 intercepts/s. About 60,000 nested SLAT soft
  page faults/s account for most of it. VMXON, VMPTRLD, INVEPT and INVVPID each ran about
  2,500 times/s, at exactly equal rates; VMREAD and VMWRITE emulation 50/s or less.

Reading (inferred from the rates, not traced): VMware's monitor turns VMX on and invalidates its
EPT context at every switch between the monitor and Linux, and Hyper-V then refills its shadow
nested page tables, about 24 faults per switch. More vCPUs or memory would not help. KVM in the
same Ubuntu VM uses Hyper-V's Enlightened VMCS and booted a like guest in 16 s.

Do not rely on this arrangement: it is slow, unsupported, and the reset takes the whole Linux VM
with it, including unsaved work. On a Linux VM under Hyper-V use KVM (`virsh-guest.sh`); for
VMware use a Linux host on bare metal.

## 10. VirtualBox on a Windows host with Hyper-V on: slow, or the VM does not start

Seen with VirtualBox 7.2.24 on a Windows 11 host with Hyper-V on and an i7-13700HX (fast and
efficiency cores), Balanced power plan.

**Very slow guest.** With Hyper-V on, VirtualBox cannot use VT-x itself and runs on the Windows
Hypervisor Platform (`VBox.log`: "VT-x is not available"). A VM started with `--type headless`
ran almost only on the efficiency cores, at about half clock, while the fast cores were idle; a
Windows installation barely moved. After `controlvm <vm> savestate` and
`startvm <vm> --type gui` the same VM ran on the fast cores and the installation went on at a
normal pace. The move between the cores was measured; how much of the gain comes from it was
not. Setting `--vm-process-priority high` made no visible difference. So if a headless guest is
very slow on such a host, start it with a window. While VirtualBox saves the state, `status`
gives `10`.

**The guest hangs at the end of its restart.** Windows 11 guest, started with a window. The screen
stays on the restart message and did not come back within 15 minutes. It happens without any tool
of ours too (a startup item in the guest ran `shutdown /r`).

| Virtual CPUs | Restarts that hung |
|---|---|
| 4 | 4 of 4 |
| 3 | 1 of 3 |
| 2 (3000 MB) | 1 of 3 |
| 1 | 0 of 5, but the guest was usable only 9 to 10 minutes later |

At the end of a restart one CPU of the guest stops the others with an NMI. In a guest that hangs,
`VBoxManage debugvm <vm> info trpmevent` shows `Type = 0x3 (Invalid!)` for the CPUs that never got
it (5 of 5 readings). It looks like
[VirtualBox issue 937](https://github.com/VirtualBox/virtualbox/issues/937). Pausing and resuming
does not help; the VM has to be powered off or reset. Shut the guest down and start the VM again
instead of restarting it: a shutdown ended cleanly 3 of 3 times.

**The firmware hangs before Windows starts.** With 2 virtual CPUs and 4096 MB it hung 5 of 5 times,
with 3072, 3500 and 3600 MB 3 of 3 each and with 3071 MB 2 of 3. With 3000 MB it was 0 of 12 and
with 2048 MB 0 of 5 (part of these starts ran on a host short of memory). With 1, 3 or 4 CPUs it did not hang (3 starts or more
each). It looks like [issue 799](https://github.com/VirtualBox/virtualbox/issues/799). Change the
number of CPUs if a guest hangs there.

**The time in the guest stops for minutes after the logon.** Seen six times with 2 to 4 CPUs, 3 to 9
minutes each, and in 1 of 5 more starts that were watched for 10 minutes without touching the guest
(98 s, it ended by itself, so a stall can also end without a call). A `status` call ended it each time it was tried. It looks like
[issue 1003](https://github.com/VirtualBox/virtualbox/issues/1003).

**"Not signed with the build certificate" when a VM starts.** Drivers of an older VirtualBox
(7.0.20 here) were still loaded after the upgrade. The installer replaces them at the next
restart of the host; restart the host before the first VM is started.

## 11. VirtualBox: every guest call fails with "Maximum number of concurrent guest sessions (32) reached"

Looks like a guest that hangs after a restart: `status` never gives `0` again, although the desktop
is up. Seen on 7.2.24 with a Windows 11 guest that started slowly.

VirtualBox keeps a guest session for each `VBoxManage guestcontrol` call. A VM takes 31 of them (the
text says 32, but the numbers used are 1 to 31), and they survive a restart of the guest. When
`VBoxManage` is killed, its session stays. `status` kills it at the time limit, so polling a slow
guest used up all of them, one per call. From then on `status`, `push`, `run` and `job` ended with
`1` within a second.

So leave time between tries of `status` while a guest starts (30 s or more), or raise
`VM_AGENT_BRIDGE_STATUS_TIMEOUT`. The wrappers say so when they end a try. Other
killed calls (a task manager, the time limit of an agent's shell tool) leave a session too.

To free them, shut the guest down and start the VM again. A restart of the guest is not enough. To
look at them: `VBoxManage guestcontrol <vm> list sessions`. The number in a name is the process id
of the `VBoxManage` that made the session.

Do not use `VBoxManage guestcontrol <vm> closesession` for it, and the wrappers never do: on 7.2.24 it
can leave the VM without control (`showvminfo`, `list sessions` and `poweroff` do not answer any
more), and then only ending the process of the VM helps, which loses unsaved work.
