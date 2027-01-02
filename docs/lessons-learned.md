# Lessons learned

[한국어](lessons-learned.ko.md)

Problems met while vm-agent-bridge was tested with real VMs: what was seen, the log, the cause and the fix. As of 2027-01-02.

- **Test environment:** a Windows 11 host (PowerShell 5.1, Hyper-V, VMware Workstation 26.5, VirtualBox 7.2.24) and Ubuntu 26.04 (KVM/libvirt).
- **Logs:** only the lines that matter, from real logs. User and PC names and SIDs are replaced by `<user>`, `<host>` and `<SID>`; `...` marks a cut. Names that start with `vab` are VMs and accounts made for the tests and deleted afterwards.
- **Confirmed / guess:** "confirmed" was seen directly, "guess" is a conclusion from the circumstances.

## First

**This tool** is a set of scripts (wrappers) that let an AI agent work inside a VM without seeing the password. The computer that runs the scripts is the host, the system inside the VM is the guest.

| Command | What it does |
|---|---|
| `status` | Checks that the VM runs and the login works |
| `push` / `pull` | Sends a file to the guest / fetches one |
| `run` / `job` | Runs a script that is in the guest / sends a script from the host, runs it and brings its log back |

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | Success | |
| 10 | The VM is off | Start it |
| 11 | The login was refused | Do not try again, check the password |
| 13 | The guest does not answer yet | Wait and try again |

**Six conclusions that came up again and again**

1. Exit code 0 sometimes only means "the request was accepted". Decide first what would prove success.
2. Look at the screen before you call a guest hung. In number 1 only a screenshot showed that it was fine.
3. Keep "wrong password" and "not ready yet" apart. Otherwise somebody changes a good password.
4. Automatic tests with fake programs do not show what a real VM does. Check on a real VM, then merge.
5. Check that a check can fail. One of ours accepted every password (see VMware, "Also").
6. Save the logs before you delete a test VM. The first two hangs of number 16 had to be reproduced from the start, because their logs were gone.

## Overview

| # | What happened | Cause | State |
|---|---|---|---|
| 1 | A VirtualBox guest seems hung after a restart | Guest sessions of killed calls pile up to the limit | The wrapper names the cause and the way out ([PR 40](https://github.com/Perk31e/vm-agent-bridge/pull/40)) |
| 2 | A VirtualBox guest is very slow | Hyper-V keeps VT-x from VirtualBox | Workaround |
| 3 | VirtualBox commands fail when run at the same time | Reading the state locks the VM for a moment | Fixed |
| 4 | Exit codes from VirtualBox are 32 too high | `guestcontrol run` adds 32 | Fixed |
| 5 | A `.ps1` on VMware ends with 1 instead of 7 | `vmrun` puts quotes around the arguments | Fixed |
| 6 | `run` and `job` do not end when VMware Tools stop | `vmrun` does not learn that the program ended | Fixed ([PR 41](https://github.com/Perk31e/vm-agent-bridge/pull/41)) |
| 7 | A restart was accepted but did not happen, or cut the guest off | Unknown; VMware falls back to a hard reset | Both wrappers warn of a hard reset |
| 8 | Making or deleting a snapshot of an encrypted VM fails, and a deletion can be half done | VMware itself, the password is right | Workaround |
| 9 | Hyper-V calls a correct password wrong | The guest had just started (while shutting down: seen, not reproduced) | Fixed ([PR 42](https://github.com/Perk31e/vm-agent-bridge/pull/42)) |
| 10 | The login works but WSL does not | The registry of the account is not loaded | An S4U task solves it |
| 11 | Registering an S4U task is refused | The process is not elevated | Solved |
| 12 | A running Linux guest is taken for one that is off | `virsh` prints translated text | Fixed |
| 13 | File names in Korean fail on libvirt | Bug of json-c 0.18, which libvirt uses | The wrapper avoids it |
| 14 | Exit code 1 only in PowerShell 5.1 | Text on stderr becomes an error | Fixed |
| 15 | VMware inside Hyper-V is very slow, and once the whole Ubuntu VM was reset | Nested virtualization | Use KVM |
| 16 | Windows on VirtualBox really hangs while it starts or restarts | Bugs of VirtualBox next to Hyper-V | Workaround |

## VirtualBox

### 1. At most 31 guest sessions per VM

A "guest session" is the connection that `VBoxManage guestcontrol` opens for each call, not a logon to Windows.

**Seen.** 15 minutes after a restart of a Windows guest `status` still did not give 0, while the screen showed the desktop.

```
$ vbox-guest.ps1 status        (exit code 1, 0.7 s)
Auth (admin) : UNKNOWN - VBoxManage exit 1: VBoxManage.exe: error: Maximum number of concurrent guest sessions (32) reached
VBoxManage.exe: error: Details: code VBOX_E_MAXIMUM_REACHED (0x80bb000e), component GuestWrap, interface IGuest, callee IUnknown

$ VBoxManage guestcontrol vab-vbox-win11 list sessions
Session #10  ID=11  User=vabtest  Status=[terminated] Name=[25552] VBoxManage Guest Control [vab-vbox-win11] - run
Session #15  ID=16  User=vabtest  Status=[starting] Name=[30952] VBoxManage Guest Control [vab-vbox-win11] - run
Session #16  ID=17  User=vabtest  Status=[error] Name=[26100] VBoxManage Guest Control [vab-vbox-win11] - run
...
Total guest sessions: 31
```

**Cause (confirmed).** When there is no answer, `status` ends `VBoxManage` at its time limit, and the session stays open. Polling a guest that starts slowly used up all of them. They survive a restart of the guest. The text says 32 and the list shows 31, because VirtualBox only hands out the numbers 1 to 31 (confirmed in the source code).

**Way out.** **Shut the guest down and start the VM again.** A restart does not clear the sessions. The wrapper says so when the sessions are used up, and after a `status` that ran into its limit it advises to leave time between the tries.

**Careful.** There is a command that closes sessions (`closesession`), but the wrapper does not use it: a program that still runs in the session ends with it.

### 2. Very slow on a host with Hyper-V on

**Seen.** A Windows installation hardly moved. Another time a small PowerShell script that asks for the boot time took 289 s, while `status` took about 10 s. So the work inside the guest is slow, not the connection.

```
00:00:03.565831 HM: HMR3Init: Attempting fall back to NEM: VT-x is not available
00:00:04.116159 NEM: NEMR3Init: Snail execution mode is active!
```

**Cause.** Hyper-V holds the virtualization feature of the CPU (VT-x), so VirtualBox falls back to a slower interface of Windows (NEM) (confirmed). A VM started without a window (`headless`) ran almost only on the efficiency cores (confirmed). How much each of the two costs was not measured.

**Workaround.** Start the VM with a window. If it already runs without one, save its state and start it again:

```
VBoxManage controlvm <vm> savestate
VBoxManage startvm <vm> --type gui
```

### 3. Commands that run at the same time fail

```
$ vbox-guest.sh status        (the VM is off: 10 expected, got 1)
VBoxManage.exe: error: The machine 'vab-vbox-win11' already has a lock request pending
VBoxManage.exe: error: Details: code VBOX_E_INVALID_OBJECT_STATE (0x80bb0007), component MachineWrap, interface IMachine, callee IUnknown
```

**Cause (confirmed).** Even `showvminfo`, which only reads, locks the VM for a moment.

**Fix.** The wrapper tries up to six times and then gives 13. The pauses are random, because equal ones collide again.

### 4. 32 is added to the exit code

When a guest program ends with 7, `guestcontrol run` ends with 39 (7+32). Codes below 32 are errors of `VBoxManage` itself, and every guest code above 93 becomes 126. The wrapper subtracts 32. Use `job` when a code above 93 matters, it reads the code from the log.

### 16. Real hangs while starting or restarting

Unlike number 1 the guest really hangs. Seen only on a host with Hyper-V on, and without our tool too. All with VirtualBox 7.2.24 and a Windows 11 guest.

**While restarting.** The screen stays on the restart message, and 15 minutes did not change that.

| Virtual CPUs | Hung |
|---|---|
| 4 | 4 of 4 |
| 3 | 1 of 3 |
| 2 | 1 of 3 |
| 1 | 0 of 5, but very slow: usable after 9 to 10 minutes |

When Windows restarts, one CPU sends the others a signal to stop (NMI). In a hung VM some CPUs had not received it (confirmed in 5 of 5 readings).

```
$ VBoxManage debugvm <vm> info trpmevent
CPU[3]: Type = 0x3 (Invalid!)        (the signal is still waiting, not delivered)
```

The symptoms are those of [VirtualBox issue 937](https://github.com/VirtualBox/virtualbox/issues/937).

**While starting.** With 2 virtual CPUs and 4096 MB it hung before Windows started (5 of 5). With 3000 MB or less it did not (3000 MB 0 of 12, 2048 MB 0 of 5, partly on a host short of memory); 3071 MB still hung 2 of 3. With 1, 3 and 4 CPUs it did not hang. See [issue 799](https://github.com/VirtualBox/virtualbox/issues/799).

**Right after the logon.** Several times the time in the guest stood still for 3 to 9 minutes and then went on. One `status` call was enough to wake it. In 5 more starts it happened once, for 98 s, and ended by itself.

**What to do.** Pause and resume do not help a guest that hung in a restart; power it off or reset it. Better, shut the guest down and start it again instead of restarting it: the shutdown ended cleanly 3 of 3 times.

### Also

- While Windows starts, the error text keeps changing. All of these mean "wait and try again":

```
+282s rc=13 ... Error starting guest session (current status is: starting)
+300s rc=13 ... Waiting for guest process failed: VERR_DUPLICATE ...
+593s rc=0  ... Auth (user) : OK
```

- An administrator account gets no elevated rights here. On Hyper-V and VMware it does.
- For up to 30 s after the start the state reads `poweroff`. With a `SessionName` next to it the VM is starting.
- In 7.2.24 `copyto --target-directory` wants the full name of the new file, not a folder. It refuses a folder that exists.

## VMware

### 5. `vmrun` puts quotes around the arguments

**Seen.** A `.ps1` with `exit 7` ended with 1.

```
before: Guest program exited with non-zero exit code: 1
after:  Guest program exited with non-zero exit code: 7
```

**Cause (confirmed).** `vmrun` wraps all the arguments in one pair of quotes.

```
sent:      powershell.exe   -NoProfile -ExecutionPolicy Bypass -File X.ps1
received:  powershell.exe  "-NoProfile -ExecutionPolicy Bypass -File X.ps1"   (read as one word, fails)
```

**Fix.** Go through `cmd.exe`, which does not mind: `cmd.exe "/c powershell.exe ... -File X.ps1"` ([PR 38](https://github.com/Perk31e/vm-agent-bridge/pull/38)). The fake `vmrun` of our tests added no quotes, so it missed this.

### 6. `run` and `job` do not end when VMware Tools stop

VMware Tools is the program in the guest that takes the commands. Its service was stopped on purpose in a running Windows 11 guest (Workstation 26.5).

| Call | Result |
|---|---|
| Started after Tools had stopped | Ends with an error after about 5 minutes |
| Tools stop while a file is copied | Ends with an error at once (3 of 3) |
| Tools stop while a program runs | Does not end (7 of 7, one watched for 60 minutes) |

```
Error: The VMware Tools are not running in the virtual machine
```

The third is the problem. Even when Tools are back after 2 s and the program ends normally, `vmrun` does not learn of it. A `job` whose script restarts the guest has the same problem.

**How to notice.** `vmrun checkToolsState` keeps saying `running`. The host's `vmware.log` gets this line within about a second:

```
TOOLS: appName=toolbox, oldStatus=1, status=0, guestInitiated=1.
```

**Fix.** `run` and `job` watch that log while they run. 10 s after a new line they end with 13, and `job` says where its log is in the guest. The work may still have finished, so look for `RC=` in that log before you run it again.

**What we had wrong.** We first wrote that every call waits forever. The test had been stopped after 200 s; waiting longer than 5 minutes showed otherwise.

### 7. Exit code 0, but nothing was done

The first three were seen on a very slow VMware guest on a Linux that is itself a Hyper-V VM (number 15).

- `reboot` ended with 0, but an encrypted guest that was still starting had not restarted after 24 minutes. Its Tools logged `Initiating reboot.` 98 s after the request; what stopped it then is unknown. On an ordinary Windows host an encrypted guest restarted 3 of 3 times, and a guest that was still starting 6 of 6 times.
- 10 s after `reboot`, `status` gave 0: the guest had not gone down yet.
- `vmrun stop soft` cut the power three times and ended with 0, each time after a restart request in the same boot that had not been carried out yet (25 s, 32 s and 25 minutes earlier). VMware stops waiting for such a request after 20 s. Its log then says `State change already in progress`. On the Windows host, with a Windows guest that is not encrypted, it ended cleanly 10 of 10 times right after a restart request and during the start.

```
Tried to soft halt. Success = 0
Trying hard powerOff
```

The same happens on a fast computer. On a Mac with Fusion 13.6.4 and an Ubuntu guest, `reboot` reset the guest hard and `stop soft` cut its power. Both returned 0 without a word, in 0.3 s instead of 3 to 8 s. About one start in four after a soft reset by `vmrun` was in that state (10 of 42), none after a power-on (0 of 30). On Windows with Workstation 26.5 all 33 soft requests in the kept logs (21 resets, 12 stops) were clean.

```
Tools: State change already in progress.
VMAutomation_ResetImpl: SoftReboot failed.
VMAutomation_Reset. Trying hard reset
```

`vmware.log` shows it before the request. After a good start one of the lines `TOOLS soft reset detected.` and `TOOLS state change 3 returned status 1` follows within a second after Tools are up. In 9 starts neither came, 8 after a soft reset by `vmrun` and 1 after one that had turned hard, and all 9 requests ended hard. With one of the lines all 63 requests were clean. Waiting does not clear it (68 and 90 s watched). The cause is not known: unlike on Linux, VMware had not given up waiting for the reset before. This sign holds for Fusion only. With Workstation the second line was missing in 5 of 5 starts on Windows, and the one reset sent in such a start was soft; on Linux 6 of 6 requests in such starts were accepted. When a clean shutdown matters, shut down from inside the guest and start the VM again.

`reboot` in both VMware wrappers now looks for `Trying hard reset` and prints a `WARN`.

**How to check.** Compare the boot time before and after: `/proc/sys/kernel/random/boot_id` on Linux changes at every boot, on Windows use `LastBootUpTime`.

### 8. Snapshots of an encrypted VM

```
Error: Authentication for encrypted virtual machine failed
```

This comes with the right password too while the VM runs, for making and for deleting a snapshot. `suspend`, `snapshot`, `start` in that order works. Do not store the password again because of this text; `listSnapshots` shows whether it is right. More in [known-issues.md](known-issues.md), section 1.

**Deleting while the VM is off or suspended is only half done** (Workstation 26.5, off 3 of 3, suspended 3 of 3):

```
Error: Cannot read the virtual machine configuration file
```

The snapshot is gone from the list, but its changes are not merged: the disk file `<vm>-00000N.vmdk` stays in use, and every further try adds one. An empty VM deleted cleanly 6 of 6 times without encryption, and failed 3 of 3 times after the same VM was encrypted. The log of `vmrun` names the step that failed:

```
SNAPSHOT: SnapshotConfigInfoReadEx: Unable to unlock dict from '<vm>.vmx'.
SNAPSHOT: Snapshot_Consolidate failed: Dictionary problem (6)
```

The files in the guest were intact afterwards (checked once). Do not delete the leftover disk file. See section 3 there.

### Also

- A VM that is not encrypted opens with any password given to `vmrun`. So our setup script reported a wrong password as checked. Now it stops when the VM opens without one ([PR 43](https://github.com/Perk31e/vm-agent-bridge/pull/43)).
- `vmrun` takes passwords only on its command line, where the process list shows them while it runs. Use a password that is used nowhere else.
- After `vmrun start ... gui` the VMware window kept the output open, and the caller waited until the window was closed. Sending the output to a file solved it.
- A new guest can give 11 during its first start, because the account does not exist yet.
- A Mac has no `timeout` command, so `status` could wait without a limit there. `perl`, which macOS has, does it now.
- Fusion has to be opened once from its disk image. Copying it to `/Applications` first and opening that copy left an empty folder there.
- On Linux `vmrun` puts two lines in front of its answer, `[AppLoader] ...` and `An up-to-date "libaio" ...`. Filter them.

## Hyper-V

### 9. A guest that has just started refuses a correct password

PowerShell Direct (the way into a Hyper-V guest without a network) then answers a correct password with:

```
The credential is invalid.
```

**Just started (confirmed).** New logins with the correct password every few seconds through a restart:

| Restart | Refused |
|---|---|
| `Restart-VM -Force` | 7 of 8 |
| `Stop-VM`, then `Start-VM` | 1 of 2 |
| `shutdown /r` in the guest | 0 of 2 |

Earlier the same answer also came while a guest was shutting down. That did not come back when it was tried again, so the connection with the shutdown is a **guess**.

The refused logins began 3 to 10 s after the start, and the answer came up to 46 s after it. The guest had nothing in its security log (event 4625) and counted no bad attempt, so it did not find the password wrong. But the error on the host is the same in every field as for a wrong password.

**Fix.** After a refusal the wrapper watches the VM for 10 s without another login. If it goes down or restarts, the code is 13. A refusal in the first 90 s after the start is 13 too. Everything else is 11. A shutdown that takes longer than 10 s can still give 11.

**Careful**
- After a 13 wait about a minute and try once more, not many times. If the password is wrong after all, every try counts towards an account lockout.
- `Restart-VM -Force` is like pulling the plug. WSL that had just been installed was broken after one. Use the wrapper's `reboot`.
- With one login after the other, three restarts showed nothing: a call can take 30 s and misses the moment. A test can hide a problem by its method.

## Windows guests

### 10. A login does not load the registry of the account

**Seen.** With nobody logged on to a VMware guest, `status` and `job` worked and WSL did not.

```
Wsl/E_ACCESSDENIED
Wsl/Service/WSL_E_DISTRO_NOT_FOUND
```

**Cause.** WSL distributions are registered in the registry of the account (`HKCU`). In a `job` with nobody logged on, `HKCU` is not that of the account but the shared `.DEFAULT` (confirmed on VMware and VirtualBox).

```
account=VAB-VMW-SH\vabsh sid=<SID> session=0
own hive HKU\SID loaded=False
HKCU\Software real key: \REGISTRY\USER\.DEFAULT\Software
```

**Way out.** Run it as an S4U scheduled task: it stores no password and runs as the account without a logon. On one VMware guest WSL failed in a `job` and ended with 0 in the S4U task. On 2027-01-02, right after a restart of another, `job` did not see the distribution of the account (2 of 2), the S4U task did and could run it. On Hyper-V both worked, with WSL 2 too, for an administrator; a run of 10 minutes ended normally. WSL 2 needs nested virtualization switched on for the VM.

**Careful**
- The registry was still loaded 60 s after the S4U task had ended. What a `job` sees can depend on what ran before it.
- On VMware the `job` of an administrator can write to `HKCU`. The value lands in `.DEFAULT`: it looks like success, but the account does not have it.
- The S4U task of an administrator runs elevated even with `-RunLevel Limited`.

### 11. Only an elevated process can register an S4U task

```
as=<host>\vabstd elevated=False session=0
## S4U
  REFUSED
  text: Access is denied.
  FQID: HRESULT 0x80070005,Register-ScheduledTask
## Interactive
  REGISTERED logon=Interactive user=vabstd level=Limited
```

An administrator without elevation is refused in the same way. For a standard account an administrator has to register the task, and that needs the password of the account, so this tool does not do it.

## Linux and libvirt

### 12. Translated output

On a host set to Korean `virsh` prints the state of a VM in Korean. The wrapper looked for the word `running` and took a running guest for one that is off. With `LC_ALL=C` the output is English. Fix the language first when you read the output of another program.

### 13. File names in Korean

```
failed to parse JSON: invalid utf-8 string
```

**Cause (confirmed).** A bug of json-c 0.18, which libvirt uses to read JSON: a check against control characters takes the bytes of such letters for negative numbers. [It is fixed in json-c](https://github.com/json-c/json-c/issues/875), but not in the package of Ubuntu 26.04 (0.18+ds-3). json-c 0.17 and the newest source accept the names, and the language setting makes no difference.

**Fix.** The wrapper sends such letters as `\uXXXX`.

### Also

- In a Linux guest `run` uses `/bin/sh`. A script with bash syntax ended with 2, which looked like an error of the wrapper. `job` uses the program named in the first line of the script.

## Writing scripts

### 14. Windows PowerShell 5.1 and 7 differ

With `$ErrorActionPreference = 'Stop'` and `2>&1` on an outside program, 5.1 ends the script with 1 at the first line on stderr, before the exit code of the program can be read. 7 does not. Set it to `Continue` for the call, and test with both versions.

### Also

- bash turns `set -e` off inside `if`, `||` and `$( )`. So a password could not be read, and the script went on and tried an empty one.
- Stop after one refused login. A command that logs in several times can lock the account.
- Before it runs, `job` overwrites the old log in the guest with a marker. Otherwise a job that never started returns the result of the last one.

## Nested virtualization

### 15. VMware on a Linux that is a Hyper-V VM

Microsoft does not support this. A Windows computer (Hyper-V) runs an Ubuntu VM, and VMware in that Ubuntu runs another guest.

**Slow (confirmed).** The first start took 8 to 13 minutes and one call 30 to 80 s. According to the counters of Hyper-V, the busiest virtual CPU of the Ubuntu VM spent only 8 to 13 % of its time on real work, and 81 to 89 % went to Hyper-V managing the VM.

**Why (guess).** VMware seems to throw away the table of memory addresses again and again, and Hyper-V fills it each time. We first blamed the virtualization instructions of the CPU; the counters showed at most 50 of them per second, so that was wrong.

**The reset (once).**
1. At the first start VMware stopped after about 6 minutes. Ubuntu was fine.

```
MONITOR PANIC: vcpu-0:VM-entry failed; VMCS valid (error code 7)
```

2. About 35 s after the second start the whole Ubuntu VM was reset. Hyper-V event 18560 names an unrecoverable error of a virtual CPU (triple fault). That VMware caused it is a **guess** from the time.

Later that day it ran for hours without trouble. It does not always fail, but it is slow and risky: use KVM there.

## More

- [known-issues.md](known-issues.md)
- [backends.md](backends.md)
