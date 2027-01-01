# Contributing to vm-agent-bridge

Bug reports, test reports and pull requests are welcome. Reports from a setup that is not
verified yet help most: macOS, a Windows guest on libvirt, or another version of a hypervisor.
See the status column and the TODO list in the [README](README.md).

You may write issues and pull requests in English or Korean. 이슈와 PR은 한국어로 쓰셔도 됩니다.

## Show what kind of contribution it is

**Pull requests and commits** start with a type, and with the area in brackets if there is one:

```
fix(virtualbox): wait until the guest answers
docs: explain exit code 13
```

| Type | Use it for | Label |
|---|---|---|
| `fix` | a bug in a script | `bug` |
| `feat` | something new: an option, a verb, a backend | `enhancement` |
| `docs` | README, `docs/`, `PROMPT.md`, pictures | `documentation` |
| `test` | only tests | `tests` |
| `ci` | the GitHub workflows | `ci` |
| `refactor` | other script changes that leave the behaviour as it is | `refactor` |

Areas: `vmware`, `virtualbox`, `hyperv`, `libvirt`, `setup`, `examples`.

Add `!` before the colon if existing users have to change something, for example
`feat(vmware)!: …`, and say what in the text.

A workflow reads the title of a pull request and sets the labels; for a pull request from a fork
it does so after the tests have run. You do not have to set them, and a title in another form does
not block anything: a maintainer corrects it.

**Issues** have a form for each kind: bug report, test report, idea. [This example](https://github.com/Perk31e/vm-agent-bridge/issues/32) shows a good one.
The form starts the title with the kind; you only add what happens, and when.

## Never post a password

- Remove passwords, and names you want to keep private, from every log and screenshot. The output of
  `status` contains the VM path, the PC name and the account.
- Do not attach credential files, not even encrypted ones.
- A process list or an event log from the host can contain the guest password: `vmrun` takes it on
  its command line.

## Report a bug or a test result

Please include:

- host OS and, on Windows, the PowerShell version (`$PSVersionTable.PSVersion`)
- hypervisor and version, guest OS
- the wrapper command you ran, its full output and its exit code (`$LASTEXITCODE` or `$?`)
- the state of the VM at that moment: off, starting, just rebooted, somebody logged on or not
- what you expected instead
- the commit you used (`git rev-parse --short HEAD`)

"It works on my setup" is a useful report too. Say which verbs you ran: `status`, `push`, `pull`,
`run`, `job`, `reboot`.

## Rules for a change

1. **The password never reaches the agent.** It must not appear in output, in an error message, in
   a log or in `config.json`. Setup scripts are run by the user, never by an agent.
2. **All scripts are in English**, comments and output included. Korean belongs in `README.ko.md`.
   Update both READMEs when you change something they describe.
3. **The wrappers behave alike.** A verb that changes in one backend changes in the others, in the
   `.ps1` and the `.sh` version, unless the hypervisor does not allow it. Document such exceptions
   in [docs/backends.md](docs/backends.md).
4. **Exit codes are an interface.** Agents decide by them. The table is in the README.
5. **Supported shells:** Windows PowerShell 5.1 and PowerShell 7 for `.ps1`; bash 3.2 (the version
   in macOS) and newer for `.sh`. Test `.ps1` changes with both versions, they differ.
6. **No new dependency** without a good reason. On Linux and macOS the scripts need `jq`.

## Run the tests

They use fake hypervisor commands and need no VM and no real credential.

Windows:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-AllTests.ps1
pwsh -NoProfile -File tests\Invoke-AllTests.ps1
```

Linux and macOS:

```bash
for t in tests/test-*.sh; do bash "$t" || echo "FAILED: $t"; done
```

On macOS the tests also need `timeout` and `setsid`. The workflow in
[.github/workflows/tests.yml](.github/workflows/tests.yml) shows how to get them. It runs all tests
on Windows, Linux and macOS for every pull request.

Add a test for a bug you fix. It should fail without the fix.

## Check with a real VM

A green test run does not prove that a change works with a real hypervisor. If you change how a
wrapper calls one, please run it against a real VM, and use one you can throw away: take a snapshot
first, and do not use a VM with work in it. Say in the pull request what you ran and what you could
not check. "Not tested with a real VM" is fine, as long as it is written down.

## Pull requests

- One topic per pull request. The template asks what was wrong, what changes and how you checked it.
- Code written with an AI agent is welcome. You are responsible for it: read it and test it before
  you open the pull request.
- Contributions are published under the [MIT license](LICENSE) of this repository.
