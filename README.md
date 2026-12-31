# vm-agent-bridge

**Let an AI agent operate your lab VMs without the agent ever seeing a guest password.**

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

It came out of a real debugging session: an agent could not get a Windows
kernel debugger (KDNET) to connect to a VMware guest, and fixing it needed
dozens of commands *inside* the guest. See
[docs/case-study-kdnet.md](docs/case-study-kdnet.md).

> Scope: your own lab/test VMs on your own machine. This is not a remote
> management product and it does not try to be one.

## Supported backends

| Backend | Host | Credential path | Status |
|---|---|---|---|
| VMware Workstation / Fusion (`vmrun`) | Windows, macOS, Linux | wrapper → `vmrun -gu/-gp` | **Verified** (Windows host, Windows 11 guest) |
| VirtualBox (`VBoxManage guestcontrol`) | Windows, macOS, Linux | wrapper → `--passwordfile` (a pipe in `.sh`, a temp file in your locked-down cred dir in `.ps1`) | Reference implementation, not yet verified |
| Hyper-V (PowerShell Direct) | Windows | `Invoke-Command -VMName -Credential` (no plaintext at all) | **Verified** (Windows 11 Pro host, Windows 11 guest; wrapper must run elevated) |
| libvirt / QEMU (`virsh` + qemu-guest-agent) | Linux | none needed (guest agent runs as root) | **Verified** (Ubuntu 26.04 host with KVM, Ubuntu 24.04 guest); Windows guest not tried |

Details and per-backend caveats: [docs/backends.md](docs/backends.md).

## Quick start (Windows host, VMware)

```powershell
# 1. Run setup yourself (never let the agent run this step).
#    It asks where to keep credentials, validates the directory, locks its ACL,
#    pops the standard Windows credential dialog, stores the result with DPAPI,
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
| `status [-Profile p]` | Is the VM up, is the guest agent running, does the credential authenticate? |
| `push <host> <guest>` | Copy a file into the guest |
| `pull <guest> <host>` | Copy a file out of the guest |
| `run <guest-script> [-NoWait]` | Run a script that is already inside the guest |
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

`13` is not a credential problem: the guest may be in recovery, on a bugcheck screen, halted in a
kernel debugger, or the host may be thrashing for memory. Look at the VM console first.
The limit defaults to 45 s and can be changed with `VM_AGENT_BRIDGE_STATUS_TIMEOUT` (seconds).
The limit applies only to `status`, in `vmrun-guest.ps1`, `vmrun-guest.sh` and `vbox-guest.sh`
(the two `.sh` wrappers need `timeout` or `gtimeout` on the host; macOS ships neither, and without one the
probe is unbounded; the PowerShell wrappers for VirtualBox and Hyper-V have no limit). `job`/`push`/`pull`/`run`/`reboot` are still unbounded. `virsh-guest.sh status` also exits `13`
for a silent agent, after virsh's own 30 s timeout.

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
setup/unix/               new-guest-credential.sh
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

- `vmrun` and `VBoxManage` take the password on their own command line or in a
  file. While the wrapper runs, a local administrator could read it from the
  process list. The pattern protects you from the **agent and its transcript**,
  not from a compromised host. Hyper-V PowerShell Direct has no such exposure.
- The agent still has full control of the guest through the wrapper. Scope the
  guest account accordingly (a non-admin profile for routine work, an admin
  profile only when needed).
- Exercised end to end: the VMware and Hyper-V wrappers on a Windows host (Windows 11 guest),
  and the libvirt wrapper on a Linux host (Linux guest). `vmrun-guest.sh` and both VirtualBox
  wrappers are written against the documented CLIs and marked as such; please open an issue or
  PR when you verify one. The two shell wrappers among them are tested against a fake `vmrun`
  and a fake `VBoxManage` (`tests/test-vmrun-stub.sh`, `tests/test-vbox-stub.sh`). That shows
  which path the wrapper takes, not how the real tool answers.

## TODO and open decisions

Things that are provisional or not verified yet. Revisit them as testing goes on.

- [ ] **Scope of hard rule 7 in `PROMPT.md`** (a general "go on, test it" is not approval to
      change guest logon or security settings). The current list (Winlogon values, automatic
      logon, accounts, policies, firewall, Defender) was written after one incident and is a
      first guess. Decide from further use whether it is too wide, too narrow, or needs
      per-VM standing approvals for disposable guests.
      First data point, from a fuzzing agent's own record of two VMs: the only change that
      clearly falls under the rule was the `AutoAdminLogon` switch. No account, firewall or
      Defender change was found. What did recur was debugging setup (page heap through IFEO
      `GlobalFlag`, crash dump settings, scheduled tasks under the existing account), and the
      rule does not say whether "policies" covers that. Open: state that debugging
      instrumentation is outside the rule but must be reported, or bring it in.
- [ ] **Verify `examples/autologon-test-toggle.ps1` on a real guest.** Only its logic was
      tested, against a scratch registry key on a host. The scheduled restore task and a real
      boot have not been exercised.
- [ ] **S4U route on the first guest.** Registering the task was refused there (`0x80070005`),
      so it is unknown whether WSL works through S4U on that VM, and why the two guests fail
      differently from `job` (`E_ACCESSDENIED` versus `WSL_E_DISTRO_NOT_FOUND`).
- [ ] **Should `status` report whether a console session exists?** Suggested in review; needs a
      code change and a check on a live guest. Until then use
      `examples/check-interactive-session.ps1`.
- [ ] **See exit code 13 on a live VirtualBox and Hyper-V guest.** Every wrapper has it now, but
      in these two it was only tried with fakes. VirtualBox: by the error texts in the 7.1
      source. Hyper-V: a failed login counts as `13` when the VM has no heartbeat.
- [ ] **`vmrun-guest.sh run`: which exit code does `vmrun` on Linux or macOS return for a failing
      guest program?** `run` passes vmrun's code through. If that is always 255, the real code is
      only in vmrun's message. `job` is not affected: it reads the code from the log.
- [ ] **Verify `vmrun-guest.sh` on a live guest.** It needs a Linux host on bare metal (or a Mac
      with Fusion). An attempt under nested Hyper-V reset the host VM; see
      `docs/known-issues.md`, section 9.
- [ ] **Encrypted VM images work only through `vmrun-guest.ps1`.** `vmrun-guest.sh` never
      passes `-vp`, and there is no Unix setup script for the image password.

Background for the first three: `docs/known-issues.md`, section 8.

## License

MIT. See [LICENSE](LICENSE).

Korean version: [README.ko.md](README.ko.md)
