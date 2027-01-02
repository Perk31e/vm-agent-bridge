# vm-agent-bridge

**AI 에이전트가 게스트 비밀번호를 한 번도 보지 않고도 실험용 VM을 제어하게 하는 방법.**

![세 칸 만화. AI 에이전트가 VM 비밀번호를 묻고, 사용자는 대화 기록에 남을까 봐 걱정합니다. 사용자가 셋업에 한 번 입력하면 암호화되어 OS 자격 증명 저장소에 들어갑니다. 에이전트는 유리 안에 VM이 든 vm-agent-bridge 인형뽑기를 하고, 로그인은 래퍼가 합니다. 비밀번호가 뭐였냐고 묻자 에이전트는 모른다고 답합니다.](docs/images/comic.ko.svg)

AI 코딩 에이전트(Claude Code, Codex, Cursor, Copilot 등)는 "이 스크립트를 VM에 복사해서 실행하고,
결과를 가져오고, 재부팅하고, 다시 확인해" 같은 일을 아주 잘합니다.
문제는 인증입니다. 모든 하이퍼바이저 CLI는 게스트 계정의 비밀번호를 요구하는데,
그 비밀번호가 에이전트의 채팅창, 프롬프트, 도구 호출을 한 번이라도 통과하면
내가 통제할 수 없는 대화 기록에 남습니다.

vm-agent-bridge는 그 문제를 푸는 작고 단순한 패턴입니다.

1. **사용자**가 자기 터미널에서, 자기가 고른(그리고 셋업 스크립트가 검증한) 디렉토리에,
   OS 자격 증명 저장소(Windows DPAPI, macOS 키체인, Linux Secret Service)로 게스트 자격 증명을 한 번 저장합니다.
2. **에이전트**는 얇은 래퍼(`run`, `push`, `pull`, `reboot`, `status`)만 호출합니다.
   래퍼가 자격 증명을 읽어 하이퍼바이저와 통신합니다. 에이전트는 파일을 읽지도, 비밀번호를 치지도, 출력에서 보지도 않습니다.
3. 바로 붙여 넣을 수 있는 [`PROMPT.md`](PROMPT.md)가 에이전트에게 규칙과 실제로 동작하는 패턴을 알려줍니다
   (핵심: 하이퍼바이저 CLI는 인라인 인수를 깨뜨리므로, 스크립트를 복사해 넣고 *그것을* 실행합니다).

![사용자가 셋업 스크립트에 게스트 암호를 한 번 입력하면 OS 자격 증명 저장소가 보관합니다. AI 에이전트는 래퍼를 호출하고, 암호는 래퍼만 읽습니다.](docs/images/how-it-works.ko.svg)

*에이전트는 명령을 보내고 출력과 종료 코드를 돌려받습니다. libvirt는 게스트 암호가 아예 필요 없습니다.*

이 패턴은 실제 디버깅 세션에서 나왔습니다. 에이전트가 VMware 게스트에 Windows 커널 디버거(KDNET)를
연결시키지 못했고, 해결하려면 게스트 *안에서* 수십 개의 명령을 실행해야 했습니다.
[docs/case-study-kdnet.md](docs/case-study-kdnet.md) 참고.

> 범위: 본인 PC에 있는 본인 소유의 실험/테스트 VM. 원격 관리 제품이 아니며 그러려고 하지도 않습니다.

## 실제로 쓰는 모습

Windows 호스트의 VirtualBox 7.2와 버려도 되는 Windows 11 게스트에서 찍은 실제 화면입니다. 모두 에이전트가
실행하는 명령입니다. 비밀번호는 미리 저장해 두었고 화면 어디에도 나오지 않습니다.

**VM이 준비됐는지, 로그인이 되는지 확인합니다.**

![status가 VM 이름, 전원 상태, Guest Additions 수준, 로그인 결과, 데스크톱 세션을 출력하고 종료 코드 0으로 끝난 화면](docs/images/status.png)

**게스트에서 스크립트를 실행하고 출력을 받습니다.** 왼쪽은 호스트이고, 오른쪽은 게스트 안에서 같은 로그를
메모장으로 연 화면입니다.

![왼쪽은 job으로 collect-nic-info.ps1을 실행해 게스트의 네트워크 어댑터를 출력한 화면, 오른쪽은 게스트 바탕 화면에서 연 로그 파일](docs/images/job-host-and-guest.png)

**파일을 넣고, 검사를 실행하고, 파일을 꺼냅니다.** 스크립트가 빈 공간이 모자란다고 판단해 7로 끝났고,
래퍼는 그 종료 코드를 그대로 돌려줍니다.

![push로 notes.txt를 게스트에 복사하고, job으로 check-free-space.ps1을 실행해 종료 코드 7을 받고, pull로 파일을 다시 가져온 화면](docs/images/push-job-pull.png)

## 지원 백엔드

| 백엔드 | 호스트 | 자격 증명 전달 경로 | 상태 |
|---|---|---|---|
| VMware Workstation / Fusion (`vmrun`) | Windows, macOS, Linux | 래퍼 → `vmrun -gu/-gp` | **검증됨** (Windows 호스트와 Windows 11 게스트, Linux 호스트와 Linux 게스트, macOS 호스트의 Fusion 13.6.4와 Linux ARM 게스트) |
| VirtualBox (`VBoxManage guestcontrol`) | Windows, macOS, Linux | 래퍼 → `--passwordfile` (`.sh`는 파이프, `.ps1`은 잠긴 cred 디렉토리의 임시 파일) | **검증됨** (Windows 호스트, Windows 11과 Ubuntu 26.04 게스트, VirtualBox 7.2); `.sh` 래퍼는 Git Bash에서 Ubuntu 게스트로 확인 |
| Hyper-V (PowerShell Direct) | Windows | `Invoke-Command -VMName -Credential` (평문 노출 없음) | **검증됨** (Windows 11 Pro 호스트, Windows 11 게스트; 래퍼는 관리자 권한으로 실행) |
| libvirt / QEMU (`virsh` + qemu-guest-agent) | Linux | 불필요 (게스트 에이전트가 root로 실행) | **검증됨** (KVM을 쓰는 Ubuntu 26.04 호스트, Ubuntu 24.04 게스트); Windows 게스트는 미확인 |

백엔드별 세부 사항과 주의점: [docs/backends.md](docs/backends.md).

## 빠른 시작 (Windows 호스트, VMware)

```powershell
# 1. 셋업은 반드시 사용자가 직접 실행합니다 (에이전트에게 맡기지 마세요).
#    자격 증명 보관 위치를 묻고, 디렉토리를 검증하고, ACL을 잠그고,
#    터미널에서 게스트 암호를 입력받아 DPAPI로 저장하고,
#    비밀이 아닌 config.json을 쓰고, 무해한 게스트 호출 한 번으로 검증합니다.
.\setup\windows\New-GuestCredential.ps1 -Backend vmware `
    -Vm "C:\Virtual Machines\Win11\Win11.vmx" -Profile user

# 관리자 작업용 두 번째 프로필 (선택)
.\setup\windows\New-GuestCredential.ps1 -Backend vmware `
    -Vm "C:\Virtual Machines\Win11\Win11.vmx" -Profile admin

# 선택: "password is required"가 나오는 VMware 암호화 이미지용.
# 별도의 -vp 비밀번호를 같은 DPAPI 자격증명 저장소에 보관합니다. 이것도 사용자가 실행합니다.
.\setup\windows\New-VmEncryptionCredential.ps1 -Profile user

# 2. PROMPT.md를 에이전트 지시문(CLAUDE.md, .cursorrules 등)에 붙여 넣습니다.

# 3. 이제 에이전트는 이렇게 일합니다:
.\backends\vmware\vmrun-guest.ps1 status
.\backends\vmware\vmrun-guest.ps1 job .\examples\collect-nic-info.ps1
.\backends\vmware\vmrun-guest.ps1 job .\my-admin-task.ps1 -Profile admin
.\backends\vmware\vmrun-guest.ps1 reboot
```

가장 많이 쓰게 될 명령은 `job`입니다. `.ps1`/`.sh`를 게스트의 공용 작업 폴더에 복사하고,
모든 출력을 로그로 리디렉션하는 작은 런처를 생성해 실행하고, 로그를 가져와 출력합니다.
따옴표 문제도, 사라지는 출력도 없습니다.

## 공통 인터페이스

모든 백엔드 스크립트는 같은 다섯 동사(와 `job`, `raw`)를 제공합니다.

| 동사 | 동작 |
|---|---|
| `status [-Profile p]` | VM이 켜져 있는지, 게스트 에이전트가 동작하는지, 자격 증명이 인증되는지. Windows 게스트(VMware, VirtualBox, Hyper-V)에서는 `Session` 줄로 데스크톱에 로그인한 사람이 있는지도 알려 줍니다. |
| `push <host> <guest>` | 파일을 게스트로 복사 |
| `pull <guest> <host>` | 파일을 게스트에서 가져오기 |
| `run <guest-script> [-NoWait]` | 이미 게스트 안에 있는 스크립트 실행 (Windows에서는 `.cmd`, `.bat`, `.ps1`) |
| `reboot` | 게스트 정상 재시작 |
| `job <host-script>` | push + 런처 생성 + run + 로그 pull을 한 번에 |
| `raw <args...>` | 자격 증명을 주입해 하이퍼바이저 CLI로 그대로 전달 |

`-Profile user`가 기본값이고, `-Profile admin`(또는 셋업 때 정의한 이름)으로 다른 자격 증명을 선택합니다.

### `status` 종료 코드

| 코드 | 의미 |
|---|---|
| `0` | VM 동작, 게스트 에이전트 응답, 자격 증명 인증 성공 |
| `10` | VM이 꺼져 있음 |
| `11` | VM을 열 수 없음 / 자격 증명 실패 (`Incorrect password`, 암호화 `-vp` 거부 포함) |
| `13` | 게스트 에이전트가 없거나 제한 시간 안에 응답하지 않음 |

VM이 꺼져 있으면 `push`, `pull`, `run`, `reboot`, `job`도 `10`을 반환하고, 게스트가
로그인을 거절하면 `11`을 반환합니다. `11`이 나오면 다시 시도하지 마세요. 시도할 때마다 그 계정의 로그인
실패가 한 번씩 쌓입니다. `13`이 나오면 잠시 기다렸다가 다시 확인하세요. 그 밖의 문제는 `1`입니다.

`13`은 자격 증명 문제가 아닙니다. 게스트가 복구 모드/블루스크린/커널 디버거 break 상태이거나,
호스트가 메모리 부족으로 스래싱 중일 수 있습니다. 먼저 VM 콘솔을 보세요.
제한 시간은 기본 45초이고 `VM_AGENT_BRIDGE_STATUS_TIMEOUT`(초)로 조정합니다.
이 제한은 VMware와 VirtualBox 래퍼의 `status`에만 적용됩니다(`.sh` 두 개는 `timeout`을 쓰고,
macOS처럼 없는 곳에서는 `perl`로 대신합니다). Hyper-V에는 약 30초의 자체 제한이 있고,
`job`/`push`/`pull`/`run`/`reboot`에는 자체 제한이 없습니다. 켜져 있는 게스트에서 VMware Tools가 멈춰
있으면 약 5분 뒤 `13`으로 끝나고, 게스트 프로그램을 실행하는 도중에 멈추면 `run`과 `job`은 곧바로 `13`으로 끝납니다.
`virsh-guest.sh status`는 virsh 자체의 30초 제한이 지나면 `13`을 반환합니다.

## 파일 위치

| 항목 | 기본 위치 | 비밀? |
|---|---|---|
| 자격 증명 파일 / 키체인 항목 | **셋업 때 사용자가 선택.** 추천: `%LOCALAPPDATA%\vm-agent-bridge\creds` (Windows), `~/.config/vm-agent-bridge/creds` (Unix) | **예** |
| `config.json` (백엔드, VM 식별자, cred 디렉토리, 프로필 → 사용자명/참조) | `%LOCALAPPDATA%\vm-agent-bridge\config.json` 또는 `~/.config/vm-agent-bridge/config.json`, `VM_AGENT_BRIDGE_CONFIG`로 재정의 | 아니오 |
| 게스트 작업 폴더 | `C:\Users\Public\vm-agent-bridge` (Windows 게스트), `/tmp/vm-agent-bridge` (Linux 게스트) | 아니오 |

셋업 스크립트는 Git 리포지토리 안, 클라우드 동기화 폴더(OneDrive, Dropbox, Google Drive, iCloud) 안,
본인 소유가 아닌 디렉토리를 거부하고, 상속 권한을 제거해 본인과 SYSTEM만 읽을 수 있게 만듭니다.
각 규칙의 이유: [docs/credential-model.md](docs/credential-model.md).

## 솔직한 한계

- `vmrun`(VMware)은 비밀번호를 명령줄로만 받습니다. 호출이 실행되는 동안 로컬 관리자와 같은 사용자의
  프로그램(Linux와 macOS에서는 모든 로컬 사용자)이 프로세스 목록에서 비밀번호를 볼 수 있습니다. 호스트가
  명령줄을 기록하면(Windows 이벤트 4688, Sysmon, EDR 제품) 그 로그에도 남습니다. 미리 암호화해서 넘겨도
  막을 수 없습니다. 저장된 비밀번호는 이미 암호화되어 있고, `vmrun`에는 평문을 줘야 하기 때문입니다. 다른
  곳에서 쓰지 않는 비밀번호를 쓰세요. VirtualBox는 파일이나 파이프로 받고, Hyper-V PowerShell Direct와
  libvirt에는 이런 노출이 없습니다. 이 패턴은 **에이전트의 대화 기록**으로부터 보호하는 것이고, 침해된
  호스트로부터 보호하는 것이 아닙니다.
- 에이전트는 래퍼를 통해 게스트를 완전히 제어합니다. 게스트 계정 권한을 그에 맞게 설계하세요
  (일상 작업은 비관리자 프로필, 관리자 프로필은 필요할 때만).
- 끝까지 실제로 실행해 본 것은 Windows 호스트의 VMware, Hyper-V, VirtualBox 래퍼, Linux 호스트의
  `vmrun-guest.sh`와 libvirt 래퍼, 그리고 Mac(Apple M2)의 `vmrun-guest.sh`입니다. `vbox-guest.sh`는 실제 Ubuntu와 Windows 11 게스트로
  실행했지만, 호스트가 Linux나 macOS가 아니라 Windows의 Git Bash였습니다. 검증하셨다면 이슈나 PR을 열어 주세요.
- 코드를 바꿀 때마다 GitHub의 Windows(PowerShell 5.1과 7), Linux, macOS 컴퓨터에서 자동 시험이 돌아갑니다.
  그 컴퓨터에는 VM이 없어서 하이퍼바이저 명령은 가짜 프로그램으로 대신합니다. 따라서 자동 시험 통과가
  실제 VM에서 동작한다는 뜻은 아닙니다.

## TODO와 미결정 사항 (10/10 해결)

잠정적이거나 아직 검증되지 않은 항목입니다. 테스트를 계속하면서 다시 판단합니다.

### 남은 것

목록에 남은 것은 없습니다. 아직 해 보지 못한 환경은 그 자체가 VM이 아닌 Linux 호스트, Intel Mac,
Mac의 Windows 게스트입니다. 이런 환경의 [테스트 결과](https://github.com/Perk31e/vm-agent-bridge/issues/new?template=2-test-report.yml)를
알려 주시면 도움이 됩니다.

<details>
<summary><b>해결한 것 (10)</b></summary>

- [x] **`vmrun-guest.sh`: 암호화 게스트의 재시작.** Mac(Fusion 13.6.4, Ubuntu 24.04 게스트)에서 3회(이
      환경에서는 부드러운 재시작이 강제 재시작으로 바뀔 수 있습니다. `docs/lessons-learned.ko.md` 7번), Windows
      호스트의 Git Bash에서 3회 모두 됐습니다. 호스트 자체가 VM인 Linux에서는 되지 않았습니다. 그 밖에 틀린
      비밀번호는 `11`이고 호출마다 한 번만 시도하는 것, Windows 11 게스트의 모든 명령(Windows 호스트의 Git
      Bash)을 확인했습니다.
- [x] **macOS의 VMware Fusion.** Apple M2, macOS 13.4.1, Fusion 13.6.4, Ubuntu 24.04 ARM64 게스트로
      확인했습니다. 실제 키체인을 쓰는 설정 스크립트, 모든 명령, 공백과 한글이 든 파일 이름, 틀린 비밀번호,
      `run`과 `job` 도중의 VMware Tools 중단, 재시작을 시험했습니다. Windows 게스트와 Intel
      Mac은 시험하지 않았습니다.
- [x] **`examples/autologon-test-toggle.ps1`의 실제 게스트 검증.** Windows 11 게스트에서 끄기, 로그온 없는
      부팅, 값을 되돌리는 예약 작업, 그다음 부팅의 로그온까지 확인했습니다. `-Action Restore`는 임시
      레지스트리 키로만 시험했습니다.
- [x] **S4U 작업으로 WSL 실행, 그리고 등록이 거부된 이유.** 아무도 로그온하지 않은 Hyper-V 게스트에서
      확인했습니다. S4U 작업으로 WSL이 됩니다. 등록은 관리자 권한으로 상승된 프로세스에서만 되고, 아니면
      `0x80070005`로 거부됩니다. `E_ACCESSDENIED`와 `WSL_E_DISTRO_NOT_FOUND`는 둘 다 계정의 프로필이
      로드되지 않았을 때 나옵니다. 첫 번째 게스트에서 다시 해 볼 수는 없었습니다.
- [x] **`status`의 `Session` 줄을 실제 게스트에서 확인.** VirtualBox(세션 이름, 로그온 없이 부팅하면
      `none`), Hyper-V(소유자, `none`), VMware(소유자, `none`)에서 확인했습니다.
      `virsh-guest.sh`에는 이 줄이 없습니다. 더 자세한
      내용은 여전히 `examples/check-interactive-session.ps1`로 확인합니다.
- [x] **실제 VirtualBox와 Hyper-V 게스트에서 종료 코드 13 확인.** 둘 다 확인했습니다. VirtualBox는 VM이
      켜지는 중, Guest Additions가 응답하기 전, 재시작 중에, Hyper-V는 재시작 중에 나왔습니다.
- [x] **`vmrun-guest.sh run`: 게스트 프로그램이 실패하면 Linux의 `vmrun`은 어떤 종료 코드를
      돌려주는가.** 게스트 프로그램의 코드를 그대로 돌려줍니다. 7로 끝나는 스크립트에서
      `Guest program exited with non-zero exit code: 7`과 종료 코드 7이 나왔습니다(Workstation 26.5).
      macOS의 Fusion도 같습니다.
- [x] **`vmrun-guest.sh`의 실제 게스트 검증.** Linux 호스트와 Linux 게스트로 확인했습니다
      (Ubuntu 26.04의 Workstation 26.5, Ubuntu 24.04 게스트): `status`, `push`, `pull`, `run`,
      `run --no-wait`, `job`, `reboot`, `raw`. 호스트 자체가 Hyper-V VM이어서 게스트 호출마다
      30~80초가 걸렸습니다. `docs/known-issues.md` 9번을 보세요.
- [x] **Unix 호스트에서 켜진 암호화 VM의 실제 검증.** 같은 Linux 호스트에서 확인했습니다. 실제
      `vmrun`으로 설정 스크립트를 실행한 뒤, 켜진 암호화 게스트에서 시작, `status`, `push`, `pull`,
      `run`, `run --no-wait`, `job`을 확인했습니다. `vmEncryption` 항목이 없으면 `status`는 11과
      `A password is required for this operation`으로 끝납니다.
- [x] **실제 VM에서 `vbox-guest.sh` 확인.** Ubuntu 20.04 게스트(VirtualBox 7.2.24)로 확인했습니다. 모든
      명령, 공백과 한글이 든 파일 이름, 틀린 비밀번호, 동시 호출 6개, 재시작입니다. 호스트는 Linux나
      macOS가 아니라 Windows의 Git Bash였고, 경로와 `secret-tool`을 대신하는 보조 스크립트를 썼습니다. Windows
      11 게스트로도 같은 것을 확인했습니다. 다만 재시작할 때 Windows가 종료 마지막 단계에서 멈춰 VM을
      리셋해야 했고, 원인은 모릅니다.

해결한 것 중 앞의 세 항목의 배경: `docs/known-issues.md` 8번.

</details>

## 기여하기

버그 제보, 테스트 결과, PR을 환영합니다. [CONTRIBUTING.md](CONTRIBUTING.md)(영어)를 봐 주세요. 이슈와 PR은
한국어로 쓰셔도 됩니다.

## 라이선스

MIT. [LICENSE](LICENSE) 참고.
