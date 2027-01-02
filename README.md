# vm-agent-bridge

**Let an AI agent operate your lab VMs without the agent ever seeing a guest password.**

![Comic in three panels. An AI agent asks for the VM password; the user worries that it would stay in the chat log. The user types it once into setup and it goes encrypted into the OS credential store. The agent plays a claw machine called vm-agent-bridge with the VM behind the glass, and the wrapper logs in. What was the password again? No idea.](docs/images/comic.svg)

An AI coding agent (Claude Code, Codex, Cursor, Copilot, your own) is great at
"copy this script into the VM, run it, bring the output back, reboot, check again".
The problem is authentication: every hypervisor CLI wants the guest account's
password, and the moment that password goes through the agent's chat window,
prompt, or tool call it is in a transcript you do not control.

vm-agent-bridge is a small, boring pattern that fixes that:

1. **You** store the guest credential once, in your own terminal, in the OS
   credential store (Windows DPAPI, macOS Keychain, Linux Secret Service),
   in a directory **you** choose and the setup script validates.
2. **The agent** only ever calls a thin wrapper (`run`, `push`, `pull`,
   `reboot`, `status`). The wrapper loads the credential and talks to the
   hypervisor. The agent never reads the file, never types the password,
   never sees it in output.
3. A ready-to-paste [`PROMPT.md`](PROMPT.md) tells the agent the rules and the
   patterns that actually work (spoiler: hypervisor CLIs mangle inline
   arguments, so you copy a script in and run *that*).

![You type the guest password once into the setup script. The OS credential store keeps it. The AI agent calls the wrapper, and only the wrapper reads the password.](docs/images/how-it-works.svg)

*The agent sends commands and gets output and an exit code back. libvirt is simpler still: it needs no guest password.*

It came out of a real debugging session: an agent could not get a Windows
kernel debugger (KDNET) to connect to a VMware guest, and fixing it needed
dozens of commands *inside* the guest. See
[docs/case-study-kdnet.md](docs/case-study-kdnet.md).

> Scope: your own lab/test VMs on your own machine. This is not a remote
> management product and it does not try to be one.

## What it looks like

Real captures: VirtualBox 7.2 on a Windows host, with a disposable Windows 11 guest. These are the
commands an agent runs. The password was stored beforehand and appears nowhere.

**Is the VM ready, and does the login work?**

![status prints the VM name, power state, Guest Additions level, login result and desktop session, and ends with exit code 0](docs/images/status.png)

**Run a script in the guest and read its output.** Left: the host. Right: the same log inside the
guest, opened in Notepad.

![Left, job runs collect-nic-info.ps1 and prints the network adapters of the guest. Right, the log file on the desktop of the guest](docs/images/job-host-and-guest.png)

**Copy a file in, run a check, copy a file out.** The script found too little free space and ended
with 7, and the wrapper passes that exit code on.

![push copies notes.txt into the guest, job runs check-free-space.ps1 and returns exit code 7, pull copies the file back](docs/images/push-job-pull.png)

## Supported backends

| Backend | Host | Credential path | Status |
|---|---|---|---|
| VMware Workstation / Fusion (`vmrun`) | Windows, macOS, Linux | wrapper → `vmrun -gu/-gp` | **Verified** (Windows host with a Windows 11 guest; Linux host with a Linux guest; macOS host with Fusion 13.6.4 and a Linux ARM guest) |
| VirtualBox (`VBoxManage guestcontrol`) | Windows, macOS, Linux | wrapper → `--passwordfile` (a pipe in `.sh`, a temp file in your locked-down cred dir in `.ps1`) | **Verified** (Windows host; Windows 11 and Ubuntu 26.04 guests, VirtualBox 7.2); the `.sh` wrapper with an Ubuntu guest, from Git Bash |
| Hyper-V (PowerShell Direct) | Windows | `Invoke-Command -VMName -Credential` (no plaintext at all) | **Verified** (Windows 11 Pro host, Windows 11 guest; wrapper must run elevated) |
| libvirt / QEMU (`virsh` + qemu-guest-agent) | Linux | none needed (guest agent runs as root) | **Verified** (Ubuntu 26.04 host with KVM, Ubuntu 24.04 guest); Windows guest not tried |

Details and per-backend caveats: [docs/backends.md](docs/backends.md).

## Quick start (Windows host, VMware)

```powershell
# 1. Run setup yourself (never let the agent run this step).
#    It asks where to keep credentials, validates the directory, locks its ACL,
#    asks for the guest password in the terminal, stores it with DPAPI,
#    writes a non-secret config.json, and verifies with one harmless guest call.
.\setup\windows\New-GuestCredential.ps1 -Backend vmware `
    -Vm "C:\Virtual Machines\Win11\Win11.vmx" -Profile user

# optional second profile for admin tasks
.\setup\windows\New-GuestCredential.ps1 -Backend vmware `
    -Vm "C:\Virtual Machines\Win11\Win11.vmx" -Profile admin

# Optional, for an ENCRYPTED VMware image (vmrun says "password is required"):
# stores the separate -vp credential with DPAPI. Run this yourself as well.
.\setup\windows\New-VmEncryptionCredential.ps1 -Profile user

# 2. Paste PROMPT.md into your agent's instructions (CLAUDE.md, .cursorrules, ...).

# 3. The agent now does things like:
.\backends\vmware\vmrun-guest.ps1 status
.\backends\vmware\vmrun-guest.ps1 job .\examples\collect-nic-info.ps1
.\backends\vmware\vmrun-guest.ps1 job .\my-admin-task.ps1 -Profile admin
.\backends\vmware\vmrun-guest.ps1 reboot
```

`job` is the command you will use most: it copies a `.ps1`/`.sh` into the
guest's shared work folder, generates a tiny launcher that redirects all output
to a log, runs it, pulls the log back, and prints it. No quoting problems, no
lost output.

## The common interface

Every backend script exposes the same five verbs (plus `job` and `raw`):

| Verb | What it does |
|---|---|
| `status [-Profile p]` | Is the VM up, is the guest agent running, does the credential authenticate? For a Windows guest (VMware, VirtualBox, Hyper-V) a `Session` line also tells whether somebody is logged on to the desktop. |
| `push <host> <guest>` | Copy a file into the guest |
| `pull <guest> <host>` | Copy a file out of the guest |
| `run <guest-script> [-NoWait]` | Run a script that is already inside the guest (on Windows: `.cmd`, `.bat` or `.ps1`) |
| `reboot` | Graceful guest restart |
| `job <host-script>` | push + launcher + run + pull log, in one step |
| `raw <args...>` | Pass-through to the hypervisor CLI with the credential injected |

`-Profile user` is the default; `-Profile admin` (or any name you defined at
setup) picks another stored credential.

### `status` exit codes

| Code | Meaning |
|---|---|
| `0` | VM running, guest agent answering, credential authenticates |
| `10` | VM not running |
| `11` | VM could not be opened / authentication failed (including `Incorrect password` and a rejected `-vp` on an encrypted VM) |
| `13` | Guest agent not running, or did not answer within the time limit |

`push`, `pull`, `run`, `reboot` and `job` also exit with `10` when the VM is not running, and with
`11` when the guest refuses the login. `11` means: do not try again, every try is one more failed
login of that account. `13` means: wait and ask again. Any other problem gives `1`.

`13` is not a credential problem: the guest may be in recovery, on a bugcheck screen, halted in a
kernel debugger, or the host may be thrashing for memory. Look at the VM console first.
The limit defaults to 45 s and can be changed with `VM_AGENT_BRIDGE_STATUS_TIMEOUT` (seconds).
The limit applies only to `status`, in the VMware and VirtualBox wrappers (the two `.sh` wrappers use
`timeout`, or `perl` where there is none, as on macOS).
Hyper-V has its own limit of about 30 s. `job`/`push`/`pull`/`run`/`reboot` have no limit of
their own; with VMware Tools stopped in a running guest they end with `13` after about 5 minutes, and
`run` and `job` soon after Tools stop while the guest program runs. `virsh-guest.sh status` also exits `13` for a silent agent, after virsh's own 30 s timeout.

## Where things live

| Thing | Default location | Secret? |
|---|---|---|
| Credential files / keychain items | **You choose at setup.** Recommended: `%LOCALAPPDATA%\vm-agent-bridge\creds` (Windows), `~/.config/vm-agent-bridge/creds` (Unix) | **Yes** |
| `config.json` (backend, VM id, cred dir, profile → username/ref) | `%LOCALAPPDATA%\vm-agent-bridge\config.json` or `~/.config/vm-agent-bridge/config.json`, override with `VM_AGENT_BRIDGE_CONFIG` | No |
| Guest work folder | `C:\Users\Public\vm-agent-bridge` (Windows guest), `/tmp/vm-agent-bridge` (Linux guest) | No |

The setup script refuses a credential directory that is inside a Git
repository, inside a cloud-synced folder (OneDrive, Dropbox, Google Drive,
iCloud), or not owned by you, and it strips inherited permissions so only you
and SYSTEM can read it. Why each rule exists:
[docs/credential-model.md](docs/credential-model.md).

## Repository layout

```
PROMPT.md                 rules + patterns to paste into the agent
config.example.json       shape of the non-secret config.json
setup/windows/            New-GuestCredential.ps1, New-VmEncryptionCredential.ps1
setup/unix/               new-guest-credential.sh, new-vm-encryption-credential.sh
backends/vmware/          vmrun-guest.ps1, vmrun-guest.sh
backends/virtualbox/      vbox-guest.ps1, vbox-guest.sh
backends/hyperv/          hyperv-guest.ps1
backends/libvirt/         virsh-guest.sh
lib/                      shared config/credential loaders
examples/                 guest-side job scripts
tests/                    self-tests with stubs and scratch data (no VM, no real credential)
docs/                     credential model, backends, known issues, case study
```

## Honest limitations

- `vmrun` (VMware) accepts the password only on its command line. While a call runs, the process
  list shows it to a local administrator and to programs of the same user (on Linux and macOS: to
  any local user). Where the host logs command lines (Windows event 4688, Sysmon, an EDR product),
  the password stays in that log. Encrypting it before it is handed over does not help: it is
  stored encrypted already, and `vmrun` needs the plain text. Use a password that is used nowhere
  else. VirtualBox gets it in a file or through a pipe, Hyper-V PowerShell Direct and libvirt have
  no such exposure. The pattern protects you from the **agent's transcript**, not from a
  compromised host.
- The agent still has full control of the guest through the wrapper. Scope the
  guest account accordingly (a non-admin profile for routine work, an admin
  profile only when needed).
- Exercised end to end: the VMware, Hyper-V and VirtualBox wrappers on a Windows host,
  `vmrun-guest.sh` and the libvirt wrapper on a Linux host, and `vmrun-guest.sh` on a Mac
  (Apple M2). `vbox-guest.sh` was run against real Ubuntu and Windows 11 guests, but from Git Bash
  on Windows, not from a Linux or macOS host. Please open an issue or PR when you verify one.
- Every change is tested automatically on GitHub's Windows (PowerShell 5.1 and 7), Linux and macOS
  machines. Those machines have no VM, so fake programs stand in for the hypervisor commands. A
  green test run therefore does not prove that a change works with a real VM.

## TODO and open decisions (10 of 10 resolved)

Things that are provisional or not verified yet. Revisit them as testing goes on.

### Still open

Nothing on the list. Not tried so far: a Linux host that is not itself a VM, an Intel Mac, and a Windows
guest on a Mac. A [test report](https://github.com/Perk31e/vm-agent-bridge/issues/new?template=2-test-report.yml)
from one of these would help.

<details>
<summary><b>Resolved (10)</b></summary>

- [x] **`vmrun-guest.sh`: restart of an encrypted guest.** Worked 3 of 3 times on a Mac (Fusion 13.6.4,
      Ubuntu 24.04 guest; a soft reset there can turn hard, see `docs/lessons-learned.md`, section 7) and 3 of 3 times from Git Bash on a Windows host. It did not work on a Linux
      host that is itself a VM. Also checked: a wrong password gives `11` and is tried once per call; a
      Windows 11 guest, every verb, from Git Bash on a Windows host.
- [x] **VMware Fusion on macOS.** Done on an Apple M2 with macOS 13.4.1, Fusion 13.6.4 and an Ubuntu
      24.04 ARM64 guest: the setup script with the real Keychain, every verb, file names with a space
      and in Korean, a wrong password, VMware Tools stopping during `run` and `job`, and restarts. Not
      tried: a Windows guest, an Intel Mac.
- [x] **Verify `examples/autologon-test-toggle.ps1` on a real guest.** Done on a Windows 11 guest:
      switching off, a boot without a logon, the task that restores it, and the logon after it.
      `-Action Restore` was tested against a scratch registry key only.
- [x] **WSL through an S4U task, and why registering one was refused.** Checked on a Hyper-V guest
      with nobody logged on: WSL works through the task. Registering it needs an elevated process,
      otherwise `0x80070005`. The errors `E_ACCESSDENIED` and `WSL_E_DISTRO_NOT_FOUND` both appear
      when the profile of the account is not loaded. The first guest itself could not be repeated.
- [x] **See the `Session` line of `status` on live guests.** Seen on VirtualBox (session name;
      `none` after a boot without a logon), on Hyper-V (owner, `none`) and on VMware (owner, `none`). `virsh-guest.sh` has no such line. `examples/check-interactive-session.ps1` still gives the fuller picture.
- [x] **See exit code 13 on a live VirtualBox and Hyper-V guest.** Seen on both: VirtualBox while the
      VM starts, before the Guest Additions answer and during a restart; Hyper-V during a restart.
- [x] **`vmrun-guest.sh run`: which exit code does `vmrun` on Linux return for a failing guest
      program?** The guest program's own code: a script that ends with 7 gave
      `Guest program exited with non-zero exit code: 7` and exit 7 (Workstation 26.5). Fusion on
      macOS does the same.
- [x] **Verify `vmrun-guest.sh` on a live guest.** Done on a Linux host with a Linux guest
      (Workstation 26.5 on Ubuntu 26.04, Ubuntu 24.04 guest): `status`, `push`, `pull`, `run`,
      `run --no-wait`, `job`, `reboot`, `raw`. The host was itself a Hyper-V VM, so every guest
      call took 30 to 80 s; see `docs/known-issues.md`, section 9.
- [x] **Verify a running encrypted VM from a Unix host.** Done on the same Linux host: the setup
      script with the real `vmrun`, then start, `status`, `push`, `pull`, `run`, `run --no-wait`
      and `job` on the running encrypted guest. Without the `vmEncryption` entry, `status` ends
      with 11 and `A password is required for this operation`.
- [x] **`vbox-guest.sh` with a real VM.** Done with an Ubuntu 20.04 guest (VirtualBox 7.2.24): every
      verb, file names with a space and in Korean, a wrong password, six calls at once, a restart.
      The host was Windows with Git Bash and helpers for the paths and for `secret-tool`, not a Linux or macOS machine.
      The same was done with a Windows 11 guest, except that Windows hung at the end of its restart
      and the VM had to be reset; the cause is not known.

Background for the first three resolved items: `docs/known-issues.md`, section 8.

</details>

## Contributing

Bug reports, test reports and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT. See [LICENSE](LICENSE).

Korean version: [README.ko.md](README.ko.md)
