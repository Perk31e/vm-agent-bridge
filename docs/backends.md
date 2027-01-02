# Backends

All wrappers expose the same verbs; see the table in the [README](../README.md#the-common-interface).
This page lists what each hypervisor needs, how the credential reaches it, and the quirks that
shaped the wrapper.

| Backend | Script | Verified |
|---|---|---|
| VMware Workstation / Fusion / Player | `backends/vmware/vmrun-guest.ps1`, `vmrun-guest.sh` | **ps1: yes** (Win11 host, WS 26, Win11 guest); **sh: yes**, Linux host and Linux guest (WS 26.5 on Ubuntu 26.04, Ubuntu 24.04 guest, plain and encrypted image), Windows 11 guest from Git Bash on a Windows host, and macOS host (Fusion 13.6.4 on an Apple M2, Ubuntu 24.04 ARM64 guest, plain image) |
| VirtualBox | `backends/virtualbox/vbox-guest.ps1`, `vbox-guest.sh` | **ps1: yes** (Win11 host, VirtualBox 7.2.24, Windows 11 and Ubuntu 26.04 guests, admin and standard accounts); **sh: Ubuntu 20.04 and Windows 11 guests**, from Git Bash on a Windows host; Linux and macOS hosts: no |
| Hyper-V | `backends/hyperv/hyperv-guest.ps1` | **yes** (Win11 Pro host, Win11 26H2 guest, admin and standard guest accounts) |
| libvirt / QEMU | `backends/libvirt/virsh-guest.sh` | **yes**, Linux guest (Ubuntu 26.04 host with KVM, Ubuntu 24.04 guest); Windows guest: no |

"Verified" means exercised end to end against a real VM. The others follow the documented CLI
and will probably need small fixes on first contact. Please send them.

## Shells

- **Host:** the `.sh` wrappers start with `#!/usr/bin/env bash`, so it does not matter whether
  you call them from bash, zsh or fish. They avoid bash 4 features (`mapfile`, associative
  arrays), because macOS ships bash 3.2. The shell tests pass on macOS in CI (with
  the fake tools), and `vmrun-guest.sh` was run with that bash on a real VM.
- **Linux guest:** the launcher runs a `job` script with the interpreter named on its first
  line and falls back to `/bin/sh` when there is none. The interpreter is called explicitly, so
  the script needs no execute bit and a `noexec` work folder does not matter. Earlier versions
  always used `/bin/sh`, so a `#!/bin/bash` script failed on dash.
- **Windows guest:** the file extension decides (`.ps1`, `.cmd`, `.bat`).

## Language of the output

Everything the scripts print is English. The PowerShell scripts also switch the messages of
PowerShell and .NET to English for their own run, so a Windows set to another language gives the
same text. Two things stay as they are: what a guest program or `vmrun`/`VBoxManage` prints, and the
error for a parameter without its value (`-Profile` at the end of the line) or, in a setup script, for
a parameter that does not exist, because Windows reports those before the script starts.

## VMware (`vmrun`)

- **Needs:** VMware Tools running in the guest. `vmrun` ships with Workstation/Fusion/Player.
  `-T ws` on Windows/Linux, `-T fusion` on macOS; the wrapper picks.
- **Credential path:** `vmrun -gu <user> -gp <password>`. There is no file or stdin option. The
  password is visible in the host process list for the duration of the call.
- **Encrypted VM images:** when VMware reports `A password is required for this operation`,
  run `setup/windows/New-VmEncryptionCredential.ps1` yourself. It stores a separate DPAPI
  credential under `vmEncryption` and the wrapper injects `-vp <password>` into every vmrun
  call as well as `-gu/-gp`. The image password and the guest account password are distinct;
  the setup prompt never reveals either one to the agent. Like `-gp`, `-vp` is visible to a
  local administrator in the host process list during that call. Without this optional config,
  the original unencrypted-VM behavior is unchanged. The script does not encrypt the VM; it refuses
  one that opens without a password, because VMware accepts any password there.
  On macOS or Linux the script is `setup/unix/new-vm-encryption-credential.sh`. It checks the
  password with `vmrun listSnapshots` before it stores anything, keeps it in the Keychain
  (service `vm-agent-bridge-vm-encryption`) or the Secret Service (attribute `vm-encryption`),
  under a name of its own for each VM path,
  and `vmrun-guest.sh` then passes `-vp` in the same way. Checked with the real `vmrun` and
  `secret-tool` on a Linux host (Workstation 26.5) against an encrypted VM that was powered off:
  without `-vp` vmrun says `A password is required for this operation`, a wrong password gives
  `Incorrect password` (both exit 255), and with the stored password the wrapper opens the image.
  The same was then run against a running encrypted guest (Ubuntu 24.04): start, `status`,
  `push`, `pull`, `run`, `run --no-wait` and `job` all worked; with the `vmEncryption` entry
  removed, `status` ended with 11 and the `A password is required` text. (On a terminal
  the wrapper now passes a made-up password in that case, so that `vmrun` cannot wait for one: also
  11, with `Incorrect password` and a line that names the setup script.) On macOS
  (Fusion 13.6.4, Apple M2, Ubuntu 24.04 ARM64 guest, real Keychain) the setup, start, `status`,
  `push`, `pull`, `run`, `job`, `raw` and three reboots worked.
- **Quirks that matter:**
  - `runProgramInGuest` mangles program arguments: inline commands grow stray empty arguments
    and lose quotes. This is why `job` exists. The wrapper passes exactly one argument string
    (`/c <path>`) and refuses guest paths containing spaces.
  - `runScriptInGuest` has been seen to hang indefinitely. Not used.
  - Host-side paths over roughly 200 characters make `copyFileFromHostToGuest` fail with
    "A file was not found". The wrapper warns; keep job scripts in a short path.
  - A non-admin guest account cannot write to `C:\` or other users' profiles. The default work
    folder `C:\Users\Public\vm-agent-bridge` is writable by everyone.
  - Each argument arrives in the guest between quotes. `powershell.exe` then takes
    `-NoProfile ... -File X` in one argument for one word and ends with 1; `cmd.exe` does not mind.
    `run` therefore starts a `.ps1` through `cmd.exe /c powershell.exe ...`.
  - vmrun does not print what the program writes, so `run` shows only the exit code. Use `job` to
    see the output.
  - `reset <vmx> soft` is a graceful restart through Tools and needs no credential. Sent while
    the guest is still booting it may be applied late or dropped; poll `status` first.
    When Tools cannot take the request, VMware resets the guest hard instead, and vmrun still returns
    0 without a word. `reboot` reads the host's `vmware.log` and prints a `WARN` line then.
    On Fusion 13.6.4 this hit 7 of 63 starts, all of them after a reset, and `raw stop <vmx> soft`
    then cuts the power in the same way. Waiting 90 s did not help. Details:
    [lessons-learned.md](lessons-learned.md), number 7.
  - Exit 0 from `reboot` means only that the request was accepted. `status` can still give `0` from
    the old boot (seen 10 s after it), and on a guest that was still busy booting the restart never
    came, although `status` kept giving `0` or `13`. To be sure, compare the boot id before and after
    (`/proc/sys/kernel/random/boot_id` on Linux, `LastBootUpTime` of `Win32_OperatingSystem` on
    Windows).
  - `raw stop <vmx> soft` can end in a hard power-off and still exit 0. Seen three times on Linux,
    each shortly after a reboot request or during boot; `vmware.log` then says
    `Tried to soft halt. Success = 0` and `Trying hard powerOff`.
  - When VMware Tools do not answer, `push`, `pull`, `run` and `job` give `13`. On a slow guest a
    `push` ended that way although the file had arrived, so check before you repeat something that
    must not run twice.
  - With the VMware Tools service stopped in a running Windows guest, `status` gives `13` after its
    time limit, and a `push`, `pull`, `run` or `job` that starts then gives `13` after about 5 minutes
    (vmrun's own limit). When Tools stop while a guest program runs, vmrun never returns, so `run` and
    `job` end it 10 s later with `13`; the program goes on in a Windows guest. In the
    Ubuntu guest it ended with Tools, because systemd ends everything in the `open-vm-tools` service. See
    [known-issues.md](known-issues.md), section 5. `checkToolsState` does not help: it keeps saying
    `running`. During a cold boot it says `installed` until Tools are up.
  - A `job` runs without the registry hive of its account when nobody is logged on: `HKU\<SID>` was
    missing and `HKCU` was `\REGISTRY\USER\.DEFAULT` (Windows 11). A standard account cannot write
    there. An administrator can, and the value then lands in `.DEFAULT`, not in the account's profile.
  - **Fusion on macOS:** open `VMware Fusion.app` once from its disk image and enter the Mac password.
    Before that `vmrun start` fails with `vmrun must be set-UID root`. macOS 13 needs Fusion 13.6.x;
    Apple silicon runs ARM guests only.
  - From Git Bash on Windows `vmrun-guest.sh` works with a Windows guest. Do not set `MSYS_NO_PATHCONV=1` or
    `MSYS2_ARG_CONV_EXCL='*'` for it: the path of the job file is then not converted, and every `job`
    ends with `A file was not found`. There is no `secret-tool` in Git Bash, so `vmrun-guest.ps1` stays
    the wrapper for a Windows host.
  - A refused login gives `11` in every verb (seen live with `status`, `run` and `push`, Linux and
    Windows guests).
  - Exit code `-196608` from `runProgramInGuest` usually means the program path did not exist.
  - Guest console output is OEM code page (CP949, CP437, ...). Have guest scripts write with
    `Out-File -Encoding utf8`; the wrapper reads logs as UTF-8.
  - Admin guest accounts get a full High-integrity token through Tools (UAC does not filter
    it), so `bcdedit`, service control and the like work from `-Profile admin`.
  - Tools-based execution does not itself create an interactive Windows logon session.
    Workloads that need one, such as WSL in some configurations, still require a logged-in
    user even when `status` reports `Auth: OK`.

## VirtualBox (`VBoxManage guestcontrol`)

- **Needs:** Guest Additions running (run level 2 or higher). VBoxManage 6.1+ for `--passwordfile`.
- **Credential path:** `--username <user> --passwordfile <file>`. `vbox-guest.ps1` writes the
  file into your credential directory (already ACL locked), uses it for one call, deletes it in
  a `finally`. A killed process leaves the file there; the next call removes such files once they
  are an hour old. `vbox-guest.sh` writes no file: it passes `stdin` as the file name and sends the
  password through a pipe. The manual names it only for `unattended`. It is in the source of 7.1,
  and a real VBoxManage 7.0.16 was seen reading the password from stdin for `run`, `mkdir`,
  `copyto`, `copyfrom` and `stat` (no VM was running). Nothing on the command line.
- **Refused login:** `status`, `push`, `pull`, `run` and `job` give `11` after one refused login, so a
  wrong password costs one attempt per call and not several. This rests on VBoxManage's text
  ("The specified user was not able to logon on guest", seen on 7.2.24 for a wrong or empty
  password and for an unknown user). `status` gives `1` for an error it does not know, not `11`.
  The VMware wrappers use the same rule for `status`, `push`, `pull`, `run` and `job`; there a wrong
  or missing image password also gives `11`.
- **Administrator accounts get no elevation.** With UAC on, a program started for a member of
  `Administrators` runs with the filtered token (medium integrity): `net session` and
  `New-LocalUser` were refused. A `-Profile admin` job that needs elevation fails for that reason,
  not because of the credential. Hyper-V (PowerShell Direct) does not have this limit.
- **Quirks:**
  - `status` tells `13` from `11` by VirtualBox's English messages. VirtualBox 7.x translates them
    into Russian and Turkish only (7.1 source), and it takes the language from its own setting or
    from the already running VBoxSVC, so `LC_ALL=C` on the wrapper would not be enough. With
    those two languages an unreachable guest or a refused login shows as `1`.
  - `reboot` uses `VBoxManage controlvm <vm> reboot`: no guest login, and a clean shutdown (seen in
    the Windows 11 event log and the journal of an Ubuntu 26.04 guest, 7.2.24). If VBoxManage refuses it, the wrapper starts
    `shutdown.exe` or `systemctl reboot` in the guest instead; on Linux that needs an account that
    may restart the system.
  - After `reboot`, `status` gives `13` until the guest is back (53 s on the tested Windows 11 guest,
    29 s on Ubuntu). It can still give `0` right after the call: wait for the `13` first, or wait
    about 15 s before polling.
  - `showvminfo` locks the VM for a moment, so calls at the same time make each other fail
    (`The object is not ready`, `already has a lock request pending`, and others). The wrapper tries
    up to six times, then gives `13`.
  - `push`, `pull`, `run` and `job` give `13` too when the guest does not answer yet. Seen on 7.2.24:
    `Error starting guest session (current status is: starting)` for 1 of 18 `run` calls made six at
    a time, and `Waiting for guest process failed: VERR_DUPLICATE` while Windows was starting.
    `status` gives `13` as well when VBoxManage ends with 1 and prints nothing, seen once in a start.
  - From Git Bash on Windows, `vbox-guest.sh` is no replacement for `vbox-guest.ps1`: Git Bash rewrites
    guest paths such as `/usr/bin/id`, and a Linux guest then answers `No such file or directory`.
    Use the `.ps1` wrapper on a Windows host.
  - A `job` runs without the registry hive of its account (seen with a standard account on Windows
    11 that was not logged on): `HKU\<SID>` was missing, `HKCU` was `\REGISTRY\USER\.DEFAULT`, and
    writing to it ended with `Requested registry access is not allowed`.
  - While the VM is starting or its saved state is being restored, `status` gives `13`, not `10`.
    Early in a start 7.2.24 still says `VMState="poweroff"`, for up to 30 s, but with a
    `SessionName`; that gives `13` too. An open settings window of a VM that is off may look the
    same (not tested). The other verbs give `10` until the VM runs, or `13` while `showvminfo` is
    refused.
  - `copyto`/`copyfrom` of 7.2.24 take `--target-directory` as the name of the new file and refuse
    an existing folder. The wrappers therefore always pass a full file name. In `push` and `pull` a
    destination is a folder when it exists as one, ends with a separator, or has a last part
    without an extension that is not the name of the source; otherwise it is the new file name.
    (VMware and libvirt: `push` takes the destination as the file name unless it ends with a
    separator; `pull` also accepts an existing folder on the host.)
  - Give the absolute path as the first word after `--` and leave `--exe` out. With `--exe`, 7.2.24
    hands every word after `--` to the program as an argument, so a repeated program name arrives
    as an extra one (`whoami whoami` fails).
  - `--wait-stdout --wait-stderr` streams output. `guestcontrol run` always waits for the program;
    only `start` returns at once, so `run --no-wait` uses that.
  - `powershell.exe -File vbox-guest.ps1 raw run ... -- prog` stops with "parameter name '' is
    ambiguous": PowerShell takes the `--` for itself. Leave it out, or call the script from a
    PowerShell session.
  - `guestcontrol run` returns the guest's exit code plus 32, and 126 for every code above 93. The
    wrappers subtract the 32. `job` reads the code from the log and has no such limit.

## Hyper-V (PowerShell Direct)

- **Needs:** elevated PowerShell on the host, Hyper-V module, Windows guest with integration
  services. `vm` in config is the VM *name*, not a path.
- **Credential path:** a `PSCredential` object passed to `New-PSSession -VMName` /
  `Invoke-Command -VMName`. No plaintext anywhere. This is the model the other hypervisors
  should have.
- **Quirks:**
  - `job` uses the same launcher as the other backends: script and launcher are copied in with
    `Copy-Item -ToSession`, the launcher writes a log ending in `RC=<exit code>`, and the log is
    copied back. `job` and `run` exit with the guest script's exit code. (Before this, both
    always exited 0: an `exit` inside a remote script block ends the block and loses the code.)
  - The wrapper must run elevated, so an agent that calls it runs elevated on the host too.
    Setup itself does not need elevation, but its last step calls `status`, which then exits `12`
    and is reported as a failed verification. Run setup from an elevated shell.
  - `run -NoWait` starts the program with `Win32_Process.Create` inside the guest, so it is not
    tied to the PowerShell Direct session that started it. A background job in that session
    would end when the wrapper closes the session.
  - `reboot` runs `shutdown.exe /r /t 5` in the guest and exits `1` if that is refused. `Heartbeat`
    can stay `OkApplicationsUnknown` on a healthy guest, so do not wait for
    `OkApplicationsHealthy`. Seen live: 13 s after `reboot`, `status` still reported `Auth OK`
    because the guest had not gone down yet. Wait until the `Uptime` line of `status` has
    dropped and `Auth` is OK.
  - Restart with `reboot`, not with `Restart-VM -Force`: that is a hard reset for the guest (events
    41 and 6008 in its System log). WSL that had just been installed was broken after one.
  - Every verb gives `11` for a refused login and `13` when the guest goes away during the call.
    PowerShell Direct reports a correct password as invalid while the guest shuts down, so after a
    refusal the wrapper watches the VM for 10 s, without a second login, before it says `11`. In the
    first 90 s after the VM started a refusal gives `13`.
  - `push` and `pull` create missing folders and accept a folder as the destination. PowerShell
    cannot pull a file with `[` or `]` in its name; the wrapper copies it to a plain name in the
    guest's temp folder first.
  - `raw` exits with the exit code of the last program it ran, or `1` when a PowerShell command
    reported an error. Text that a program writes to stderr does not count as a failure.
  - `raw` takes PowerShell text. A trailing option such as `-ErrorAction SilentlyContinue` is
    bound by the wrapper itself (it is a common parameter of the wrapper script) and never
    reaches the guest. Pass the whole command as one quoted string:
    `raw "Remove-Item C:\x.txt -ErrorAction SilentlyContinue"`.
  - A guest that is shutting down refuses a correct password with "The credential is invalid",
    while its heartbeat is still good (seen live). So after a refusal `status` watches the VM for
    10 s without another login and exits `13` if it goes down or restarts, otherwise `11`. Any
    other connection error is `13`. A shutdown that takes longer than 10 s can still give `11`.
  - A guest that has just started refuses a correct password too, most often after a hard restart:
    `Restart-VM -Force` 7 of 8, `Stop-VM` and `Start-VM` 1 of 2, `shutdown /r` in the guest 0 of 2.
    The refused logins began 3 to 10 s after the start, and the answer came up to 46 s after it.
    The guest counts nothing (no event 4625, no bad password attempt), but on the host the error is
    the same in every field as for a wrong password. So a refusal in the first 90 s gives `13`: wait
    a minute and try once more, not again and again, because every try with a wrong password counts
    towards an account lockout. A password that really is wrong gives `11` after that.
  - A standard guest account works without extra setup. Tried with a local account that is a
    member of `Users` only: `status`, `job` (exit code 7 returned) and `push` succeeded, and
    `whoami /groups` showed `BUILTIN\Users` at Medium integrity. It did not have to be added to
    `Remote Management Users`. `run`, `pull`, `run -NoWait` and `reboot` were tried with the
    administrator account only.
  - `Copy-Item -ToSession/-FromSession` handles file transfer.
  - Linux guests would need PowerShell installed in the guest; not covered.

## libvirt / QEMU (`virsh qemu-agent-command`)

- **Needs:** `qemu-guest-agent` running in the guest, a virtio-serial channel, `virsh`, `jq`.
- **Credential path:** none. The agent runs as root in the guest; libvirt decides whether *you*
  may talk to the domain (libvirt group, polkit). Profiles are ignored; `--profile` is accepted
  and discarded so the agent-facing interface stays identical.
- **Quirks:**
  - File transfer is `guest-file-open/write/read/close` with base64 chunks. Fine for scripts and
    logs, slow for anything large. Measured on a small KVM guest: a 5 MB file took 4 s to push
    and 3.4 s to pull, so a little over 1 MB/s.
  - `guest-exec` returns a pid; the wrapper polls `guest-exec-status` once per second.
  - `virsh reboot --mode agent` is the graceful path.
  - On Windows guests the QEMU guest agent service must be installed from the virtio-win ISO.
    A Windows guest has not been tried.
  - A non-root user's `virsh` uses `qemu:///session`, where a domain created with `sudo` or
    virt-manager does not exist. Export `LIBVIRT_DEFAULT_URI=qemu:///system` (and be in the
    `libvirt` group) in the environment the agent runs the wrapper from.
  - With json-c 0.18 (Ubuntu 26.04) libvirt refuses an agent command that holds raw UTF-8 ("failed to
    parse JSON: invalid utf-8 string"). It is a bug of that json-c version. The wrapper sends such characters as `\uXXXX`, so file names and arguments may
    hold any character, also in `raw`.
  - `status` exits `13` when the agent does not answer. After `reboot` that lasted about 10 s on
    a small KVM guest: poll `status` until it has failed once and then succeeds. Each failing
    poll can take up to 30 s (`--timeout 30`).
  - `run --no-wait` returns the guest pid; the program keeps running in the guest.
  - `push`, `pull`, `run` and `job` exit `10` at once when the domain is not running, and a call
    whose agent stops answering ends with `13`. That includes a guest that reboots while a `job`
    runs, also when it is already back and its `/tmp` is empty. Before that check `job` waited forever on a
    guest that was shut off.
  - A `job` may run longer than the 30 s agent timeout (a 40 s script was tried): the timeout
    applies to each agent call, not to the script.
  - `run` keeps stdout and stderr apart. UTF-8 output comes back byte for byte.
  - The wrapper calls `virsh` with `LC_ALL=C`. `virsh` translates its output, and on a host
    set to Korean a running guest was taken for one that is off.
  - A script file name with a space works with `job` here (the VMware wrapper refuses it).
  - Everything runs as root in the guest. There is no less-privileged profile on this backend.

## Rules for `job` on every backend

- The script name must not contain a quote or `%` and must not end in `.log`: the log of `x.sh`
  is `x.log`, in the same folder.
- The exit code is the last `RC=` line of the log. The shell wrappers can return only 0-255: a
  larger or negative guest code is cut to its low 8 bits, never to 0, and the full number is
  printed on stderr.

## Adding a backend

Copy the closest wrapper, keep the verbs and their exit codes (`10` = VM not running, `11` =
auth failed, `12` = host prerequisite missing, `13` = guest agent not running or not answering
(implemented by `status` in every wrapper), otherwise the guest script's code), load the
credential through `lib/common.*`, and never let the password reach stdout, stderr or a log.
Add a row to the tables above with "Verified: no" until someone has run it for real.

Five rules for a wrapper, all learned from bugs:

- Load the credential with `vab_load_auth` as a plain command at the top level of the verb.
  Inside `if`, `||`, `&&` or `$( )` bash switches `set -e` off, and a failed read of the secret
  once went on to a login attempt with an empty password. The login function must refuse to call
  the hypervisor when nothing is loaded (`vab_require_auth`).
- In `job`, replace the guest log before the launcher runs (`vab_job_marker`, `Write-VabJobMarker`), stop if that
  fails, and keep the launcher's exit code (`vab_job_result`). Otherwise a launcher that never
  starts hands back the log of an earlier job with the same name.
- Do not write the password to a file, not even briefly. An `EXIT` trap does not always delete
  it: a second SIGTERM (`timeout` sends two) or a subshell gets in the way. Use a pipe.
- In a PowerShell wrapper, call the hypervisor tool with `$ErrorActionPreference = 'Continue'`.
  Windows PowerShell 5.1 turns redirected stderr into error records, and with `Stop` the first one
  ends the script with 1, before the exit code is read. Wrap the call in `try { } catch { throw }`,
  or a tool that cannot be started goes unnoticed. PowerShell 7 does not show this, so run
  `tests/Test-WrapperExitCodes.ps1` with `powershell.exe`.
- Stop at the first refused login. Every further call is another failed login and can lock the
  guest account.
