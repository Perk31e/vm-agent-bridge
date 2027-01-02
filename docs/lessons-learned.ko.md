# 알게 된 것과 장애 처리 기록

[English](lessons-learned.md)

vm-agent-bridge를 실제 VM으로 시험하면서 겪은 문제, 그때의 로그, 원인과 해결을 모았습니다. 2027-01-02 기준입니다.

- **시험 환경:** Windows 11 호스트(PowerShell 5.1, Hyper-V, VMware Workstation 26.5, VirtualBox 7.2.24), Ubuntu 26.04(KVM/libvirt).
- **로그:** 실제 로그에서 필요한 줄만 옮겼습니다. 사용자와 PC 이름, SID는 `<user>`, `<host>`, `<SID>`로 가렸고, 생략한 곳은 `...`입니다. `vab`로 시작하는 이름은 시험용으로 만들었다가 지우는 VM과 계정입니다.
- **확인 / 추측:** "확인"은 실제로 본 것, "추측"은 정황으로 판단한 것입니다.

## 먼저 알아 둘 것

**이 도구는** AI 에이전트가 비밀번호를 보지 않고 VM 안의 일을 하게 해 주는 스크립트(래퍼)입니다. 스크립트를 실행하는 컴퓨터가 호스트, VM 안의 운영체제가 게스트입니다.

| 명령 | 하는 일 |
|---|---|
| `status` | VM이 켜져 있고 로그인되는지 확인 |
| `push` / `pull` | 파일을 게스트로 보내기 / 가져오기 |
| `run` / `job` | 게스트에 있는 스크립트 실행 / 호스트의 스크립트를 보내서 실행하고 로그까지 가져오기 |

| 종료 코드 | 뜻 | 할 일 |
|---|---|---|
| 0 | 성공 | |
| 10 | VM이 꺼져 있음 | VM 켜기 |
| 11 | 로그인 거부 | 다시 시도하지 말고 비밀번호 확인 |
| 13 | 게스트가 아직 답하지 않음 | 기다렸다가 다시 |

**여러 번 겪고 얻은 결론 여섯 가지**

1. 종료 코드 0은 "요청을 받았다"는 뜻일 때가 있습니다. 무엇을 보면 성공인지 먼저 정하고 시작합니다.
2. "멈췄다"고 판단하기 전에 화면을 봅니다. 1번은 화면을 찍어 보고서야 게스트가 정상임을 알았습니다.
3. "비밀번호가 틀림"과 "아직 준비 안 됨"을 구분합니다. 섞이면 멀쩡한 비밀번호를 바꾸게 됩니다.
4. 가짜 프로그램으로 하는 자동 시험은 실제 VM의 동작을 보여 주지 못합니다. 실제 VM에서 실행해 확인한 뒤에 병합합니다.
5. 확인 절차가 실패할 수도 있는지 확인합니다. 우리 스크립트 하나는 아무 암호나 받아들였습니다 (VMware의 "그 밖에").
6. 시험용 VM을 지우기 전에 로그를 챙깁니다. 16번의 처음 두 번은 로그가 지워져 처음부터 다시 재현해야 했습니다.

## 목록

| # | 겪은 일 | 원인 | 상태 |
|---|---|---|---|
| 1 | VirtualBox 게스트가 재시작 뒤 멈춘 것처럼 보임 | 강제로 끝낸 호출의 게스트 세션이 쌓여 한도가 참 | 원인과 해결 방법을 알려 줌 ([PR 40](https://github.com/Perk31e/vm-agent-bridge/pull/40)) |
| 2 | VirtualBox 게스트가 매우 느림 | Hyper-V 때문에 VT-x를 직접 쓰지 못함 | 우회 방법 있음 |
| 3 | VirtualBox 명령을 동시에 호출하면 서로 실패 | 상태 조회가 VM을 잠깐 잠금 | 해결 |
| 4 | VirtualBox의 종료 코드가 32만큼 큼 | `guestcontrol run`이 32를 더함 | 해결 |
| 5 | VMware에서 `.ps1`이 7 대신 1로 끝남 | `vmrun`이 인자마다 따옴표를 붙임 | 해결 |
| 6 | VMware Tools가 멈추면 `run`과 `job`이 끝나지 않음 | `vmrun`이 프로그램이 끝난 것을 알지 못함 | 해결 ([PR 41](https://github.com/Perk31e/vm-agent-bridge/pull/41)) |
| 7 | 재시작 요청은 성공했는데 재시작하지 않거나, 게스트가 강제로 재시작됨 | 모름. 강제 재시작은 VMware가 대신 하는 동작 | 강제 재시작이면 두 래퍼 모두 알려 줌 |
| 8 | 암호화 VM의 스냅샷을 만들거나 지울 때 실패하고, 삭제는 반만 되기도 함 | VMware의 동작, 암호는 맞음 | 우회 방법 있음 |
| 9 | Hyper-V가 맞는 비밀번호를 틀렸다고 함 | 게스트가 막 켜진 뒤였음 (꺼지는 중에도 본 적 있으나 재현하지 못함) | 해결 ([PR 42](https://github.com/Perk31e/vm-agent-bridge/pull/42)) |
| 10 | 로그인은 되는데 WSL이 안 됨 | 계정의 레지스트리가 로드되지 않음 | S4U 작업으로 해결 |
| 11 | S4U 작업 등록이 거부됨 | 관리자 권한으로 실행하지 않음 | 해결 |
| 12 | 켜진 Linux 게스트를 꺼졌다고 판단 | `virsh`의 출력이 한국어로 번역됨 | 해결 |
| 13 | libvirt에서 한글 파일 이름이 실패 | libvirt가 쓰는 json-c 0.18의 버그 | 래퍼에서 우회 |
| 14 | PowerShell 5.1에서만 종료 코드가 1 | stderr 출력이 오류로 바뀜 | 해결 |
| 15 | Hyper-V 안의 VMware가 아주 느리고, 한 번은 Ubuntu VM 전체가 리셋됨 | 중첩 가상화 | KVM 사용 |
| 16 | VirtualBox의 Windows가 켜지거나 재시작하다가 정말로 멈춤 | Hyper-V와 함께 쓸 때 생기는 VirtualBox 버그 | 우회 방법 있음 |

## VirtualBox

### 1. 게스트 세션은 VM마다 31개까지

여기서 "게스트 세션"은 `VBoxManage guestcontrol`이 호출마다 여는 연결입니다. Windows에 로그온한 세션과는 다릅니다.

**증상.** Windows 게스트를 재시작하고 15분이 지나도 `status`가 0이 되지 않았습니다. 그런데 화면에는 바탕 화면이 떠 있었습니다.

```
$ vbox-guest.ps1 status        (종료 코드 1, 0.7초)
Auth (admin) : UNKNOWN - VBoxManage exit 1: VBoxManage.exe: error: Maximum number of concurrent guest sessions (32) reached
VBoxManage.exe: error: Details: code VBOX_E_MAXIMUM_REACHED (0x80bb000e), component GuestWrap, interface IGuest, callee IUnknown

$ VBoxManage guestcontrol vab-vbox-win11 list sessions
Session #10  ID=11  User=vabtest  Status=[terminated] Name=[25552] VBoxManage Guest Control [vab-vbox-win11] - run
Session #15  ID=16  User=vabtest  Status=[starting] Name=[30952] VBoxManage Guest Control [vab-vbox-win11] - run
Session #16  ID=17  User=vabtest  Status=[error] Name=[26100] VBoxManage Guest Control [vab-vbox-win11] - run
...
Total guest sessions: 31
```

**원인 (확인).** `status`는 답이 없으면 제한 시간 뒤에 `VBoxManage`를 강제로 끝냅니다. 이때 세션은 닫히지 않습니다. 느리게 켜지는 게스트를 계속 확인하다가 한도가 찼습니다. 세션은 게스트를 재시작해도 남습니다. 오류 문구는 32개인데 목록에는 31개뿐인 이유는, VirtualBox가 세션 번호를 1부터 31까지만 쓰기 때문입니다 (소스 코드에서 확인).

**해결.** 게스트를 **종료한 뒤 VM을 다시 켭니다.** 재시작으로는 세션이 지워지지 않습니다. 래퍼는 세션이 가득 차면 이 방법을 알려 주고, 시간 초과로 끝난 `status`에는 시도 사이에 간격을 두라는 안내를 붙입니다.

**조심할 점.** 세션을 닫는 명령(`closesession`)도 있지만 래퍼는 쓰지 않습니다. 세션을 닫으면 그 안에서 아직 실행 중인 프로그램도 끝납니다.

### 2. Hyper-V가 켜진 호스트에서는 아주 느림

**증상.** Windows 설치가 거의 진행되지 않았습니다. 다른 때에는 부팅 시각을 묻는 작은 PowerShell 스크립트가 289초 걸렸는데, 같은 시간대의 `status`는 약 10초였습니다. 연결이 아니라 게스트 안의 실행이 느린 것입니다.

```
00:00:03.565831 HM: HMR3Init: Attempting fall back to NEM: VT-x is not available
00:00:04.116159 NEM: NEMR3Init: Snail execution mode is active!
```

**원인.** Hyper-V가 CPU의 가상화 기능(VT-x)을 쓰고 있어서, VirtualBox는 Windows가 제공하는 더 느린 방식(NEM)으로 실행됩니다 (확인). 창 없이(`headless`) 켠 VM은 거의 CPU의 저전력 코어에서만 실행됐습니다 (확인). 두 가지가 각각 속도를 얼마나 떨어뜨리는지는 측정하지 못했습니다.

**우회.** 창이 있는 방식으로 켭니다. 이미 창 없이 켜져 있으면 상태를 저장한 뒤 다시 켭니다.

```
VBoxManage controlvm <vm> savestate
VBoxManage startvm <vm> --type gui
```

### 3. 동시에 호출하면 서로 실패

```
$ vbox-guest.sh status        (꺼진 VM이라 10이어야 하는데 1)
VBoxManage.exe: error: The machine 'vab-vbox-win11' already has a lock request pending
VBoxManage.exe: error: Details: code VBOX_E_INVALID_OBJECT_STATE (0x80bb0007), component MachineWrap, interface IMachine, callee IUnknown
```

**원인 (확인).** 상태를 읽는 `showvminfo`도 VM을 잠깐 잠급니다.

**해결.** 잠시 기다렸다가 여섯 번까지 시도하고, 그래도 안 되면 13으로 끝냅니다. 기다리는 시간은 무작위입니다. 같은 간격이면 다시 부딪힙니다.

### 4. 종료 코드에 32가 더해짐

게스트 프로그램이 7로 끝나면 `guestcontrol run`은 39(7+32)로 끝납니다. 32보다 작은 코드는 `VBoxManage` 자신의 오류이고, 게스트 코드가 93보다 크면 모두 126이 됩니다. 래퍼가 32를 빼서 돌려줍니다. 93보다 큰 코드가 정확히 필요하면 로그에서 읽는 `job`을 씁니다.

### 16. 켜지거나 재시작하다가 정말로 멈춤

1번과 달리 게스트가 실제로 멈춥니다. Hyper-V가 켜진 호스트에서만 봤고, 우리 도구를 쓰지 않아도 생깁니다. 모두 VirtualBox 7.2.24와 Windows 11 게스트입니다.

**재시작할 때.** 화면이 재시작 안내에서 멈추고, 15분을 기다려도 풀리지 않았습니다.

| 가상 CPU | 멈춘 횟수 |
|---|---|
| 4개 | 4회 중 4회 |
| 3개 | 3회 중 1회 |
| 2개 | 3회 중 1회 |
| 1개 | 5회 중 0회. 대신 매우 느려서 다시 쓸 수 있을 때까지 9~10분 |

Windows는 재시작할 때 CPU 하나가 다른 CPU들에 정지 신호(NMI)를 보냅니다. 멈춘 VM을 살펴보니 이 신호를 받지 못한 CPU가 있었습니다 (값을 읽은 5회 모두 확인).

```
$ VBoxManage debugvm <vm> info trpmevent
CPU[3]: Type = 0x3 (Invalid!)        (신호가 전달되지 않고 남아 있음)
```

알려진 [VirtualBox 이슈 937](https://github.com/VirtualBox/virtualbox/issues/937)과 증상이 같습니다.

**켤 때.** 가상 CPU가 2개이고 메모리가 4096 MB이면 Windows가 시작되기 전에 멈췄습니다(5회 중 5회). 메모리를 3000 MB 이하로 줄이면 멈추지 않았습니다(3000 MB 12회 중 0회, 2048 MB 5회 중 0회. 일부는 호스트 메모리가 부족할 때 한 시험). 3071 MB에서는 3회 중 2회 멈췄습니다. CPU가 1개, 3개, 4개일 때는 멈추지 않았습니다. [이슈 799](https://github.com/VirtualBox/virtualbox/issues/799)와 같습니다.

**로그온 직후.** 게스트의 시간이 3~9분 멈췄다가 다시 흐르는 일도 여러 번 있었습니다. 이때는 `status`를 한 번 실행하면 다시 움직였습니다. 그 뒤 5회를 더 켜 보니 한 번 나왔고, 98초 뒤에 저절로 풀렸습니다.

**대처.** 재시작하다 멈추면 일시 정지와 재개로는 풀리지 않습니다. 전원을 끄거나 리셋해야 합니다. 재시작 대신 게스트를 종료한 뒤 다시 켜는 방법이 낫습니다. 게스트의 종료는 3회 모두 정상으로 끝났습니다.

### 그 밖에

- Windows가 켜지는 동안에는 오류 문구가 계속 바뀝니다. 모두 "기다렸다 다시"입니다.

```
+282s rc=13 ... Error starting guest session (current status is: starting)
+300s rc=13 ... Waiting for guest process failed: VERR_DUPLICATE ...
+593s rc=0  ... Auth (user) : OK
```

- 관리자 계정으로 실행해도 관리자 권한은 받지 못합니다. Hyper-V와 VMware에서는 받습니다.
- VM을 켠 직후 최대 30초 동안 상태가 `poweroff`로 나옵니다. `SessionName`이 함께 있으면 켜지는 중입니다.
- 7.2.24에서 `copyto --target-directory`에는 폴더가 아니라 새 파일의 전체 이름을 줘야 합니다. 이미 있는 폴더를 주면 거부합니다.

## VMware

### 5. `vmrun`은 인자마다 따옴표를 붙임

**증상.** `exit 7`로 끝나는 `.ps1`이 1로 끝났습니다.

```
고치기 전: Guest program exited with non-zero exit code: 1
고친 뒤:   Guest program exited with non-zero exit code: 7
```

**원인 (확인).** `vmrun`은 받은 인자 전체를 따옴표로 감쌉니다.

```
보낸 것:  powershell.exe   -NoProfile -ExecutionPolicy Bypass -File X.ps1
받은 것:  powershell.exe  "-NoProfile -ExecutionPolicy Bypass -File X.ps1"   (단어 하나로 읽고 실패)
```

**해결.** 따옴표에 영향을 받지 않는 `cmd.exe`를 거칩니다: `cmd.exe "/c powershell.exe ... -File X.ps1"` ([PR 38](https://github.com/Perk31e/vm-agent-bridge/pull/38)). 자동 시험의 가짜 `vmrun`은 따옴표를 붙이지 않아서 이 문제를 놓쳤습니다.

### 6. VMware Tools가 멈추면 `run`과 `job`이 끝나지 않음

VMware Tools는 게스트 안에서 명령을 받아 주는 프로그램입니다. 켜진 Windows 11 게스트에서 이 서비스를 일부러 멈춰 봤습니다(Workstation 26.5).

| 호출 | 결과 |
|---|---|
| Tools가 멈춘 뒤에 시작 | 약 5분 뒤 오류로 끝남 |
| 파일을 복사하는 도중에 멈춤 | 바로 오류로 끝남 (3회 중 3회) |
| 프로그램을 실행하는 도중에 멈춤 | 끝나지 않음 (7회 중 7회) |

```
Error: The VMware Tools are not running in the virtual machine
```

세 번째가 문제입니다. Tools가 2초 만에 돌아오고 프로그램이 정상으로 끝나도, `vmrun`은 그 사실을 알지 못합니다. 한 번은 60분 동안 지켜봤지만 끝나지 않았습니다. 스크립트가 게스트를 재시작하는 `job`도 똑같이 끝나지 않았습니다.

**알아내는 방법.** `vmrun checkToolsState`는 Tools가 멈춰도 계속 `running`이라고 답합니다. 호스트의 `vmware.log`에는 1초쯤 안에 이 줄이 남습니다.

```
TOOLS: appName=toolbox, oldStatus=1, status=0, guestInitiated=1.
```

**해결.** `run`과 `job`은 실행하는 동안 이 로그를 지켜봅니다. 새 줄이 생기면 10초 뒤 13으로 끝내고, `job`은 게스트에 있는 로그의 위치를 알려 줍니다. 13이 나와도 작업은 끝까지 실행됐을 수 있으므로, 다시 실행하기 전에 그 로그에서 `RC=`를 확인합니다.

**틀렸던 생각.** 처음에는 모든 호출이 끝없이 기다린다고 적었습니다. 200초에서 시험을 멈췄기 때문이고, 5분을 넘겨 기다려 보니 달랐습니다.

### 7. 종료 코드 0인데 일이 되지 않은 경우

아래 세 가지는 Hyper-V VM 안의 Linux에서 실행한, 아주 느린 VMware 게스트에서 봤습니다(15번).

- `reboot`이 0으로 끝났지만, 부팅이 아직 끝나지 않았던 암호화 게스트는 24분이 지나도 재시작하지 않았습니다. 요청 98초 뒤 게스트의 Tools가 `Initiating reboot.`을 남겼지만, 그 뒤에 무엇이 막았는지는 모릅니다. 일반 Windows 호스트에서는 암호화한 게스트가 3회 중 3회, 부팅 중이던 게스트가 6회 중 6회 재시작했습니다.
- `reboot` 10초 뒤의 `status`는 0이었지만, 아직 꺼지기 전이었습니다.
- `vmrun stop soft`가 세 번 강제로 전원을 끄고 0으로 끝났습니다. 모두 같은 부팅에서 먼저 보낸 재시작 요청이 아직 실행되지 않은 때였습니다(25초, 32초, 25분 전). VMware는 이런 요청을 20초까지만 기다립니다. 이때 로그에는 `State change already in progress`가 남습니다. Windows 호스트의 암호화하지 않은 Windows 게스트는 재시작 요청 직후와 부팅 중에도 10회 모두 정상으로 꺼졌습니다.

```
Tried to soft halt. Success = 0
Trying hard powerOff
```

빠른 컴퓨터에서도 생깁니다. Fusion 13.6.4를 쓰는 Mac의 Ubuntu 게스트에서 `reboot`은 게스트를 강제로 재시작했고, `stop soft`는 전원을 그냥 껐습니다. 둘 다 아무 말 없이 0으로 끝났고, 보통 3~8초 걸리는 일이 0.3초 만에 끝났습니다. `vmrun`으로 정상 재시작한 뒤의 부팅은 넷 중 하나꼴로 이런 상태였고(42회 중 10회), 전원을 켠 뒤의 부팅에서는 없었습니다(30회 중 0회). Windows의 Workstation 26.5에서는 남아 있는 로그의 요청 33회(재시작 21회, 종료 12회)가 모두 정상이었습니다.

```
Tools: State change already in progress.
VMAutomation_ResetImpl: SoftReboot failed.
VMAutomation_Reset. Trying hard reset
```

`vmware.log`를 보면 요청하기 전에도 알 수 있습니다. 정상 부팅에서는 Tools가 켜지고 1초 안에 `TOOLS soft reset detected.`와 `TOOLS state change 3 returned status 1` 중 적어도 한 줄이 나옵니다. 부팅 9회에서는 두 줄 모두 나오지 않았습니다. 8회는 `vmrun`으로 정상 재시작한 뒤, 1회는 그 재시작이 강제로 바뀐 뒤의 부팅이었고, 9회 모두 다음 요청이 강제로 끝났습니다. 한 줄이라도 나온 부팅에서는 요청 63회가 모두 정상이었습니다. 기다려도 풀리지 않습니다(68초와 90초까지 확인). 원인은 모릅니다. Linux와 달리 VMware가 앞선 재시작 요청을 기다리다 포기한 기록은 없었습니다. 이 방법은 Fusion에서만 통합니다. Workstation에서는 둘째 줄이 없어도 요청이 받아들여졌습니다. Windows는 그런 부팅 5회 가운데 한 번 재시작해 보니 정상이었고, Linux는 요청 6회가 모두 받아들여졌습니다. 꼭 정상으로 꺼야 한다면 게스트 안에서 종료한 뒤 VM을 다시 켭니다.

이제 두 VMware 래퍼의 `reboot`은 `Trying hard reset`을 찾아 `WARN`으로 알려 줍니다.

**확인 방법.** 전후의 부팅 시각을 비교합니다. Linux는 부팅할 때마다 바뀌는 `/proc/sys/kernel/random/boot_id`, Windows는 `LastBootUpTime`입니다.

### 8. 암호화 VM의 스냅샷

```
Error: Authentication for encrypted virtual machine failed
```

암호가 맞아도 VM이 켜져 있으면 이렇게 실패합니다. 스냅샷을 만들 때도, 지울 때도 그렇습니다. `suspend`, `snapshot`, `start` 순서로 하면 됩니다. 이 오류만 보고 암호를 다시 저장하지 마세요. 암호가 맞는지는 `listSnapshots`로 확인합니다. 자세한 내용은 [known-issues.md](known-issues.md) 1번에 있습니다.

**꺼졌거나 일시 중단된 VM에서는 삭제가 반만 됩니다** (Workstation 26.5, 꺼짐 3회 중 3회, 일시 중단 3회 중 3회):

```
Error: Cannot read the virtual machine configuration file
```

스냅샷은 목록에서 사라지지만 변경된 내용은 합쳐지지 않습니다. 디스크 파일 `<vm>-00000N.vmdk`가 계속 쓰이고, 다시 시도할 때마다 하나씩 늘어납니다. 빈 VM 하나로 비교하니 암호화하기 전에는 6회 모두 정상으로 지워졌고, 같은 VM을 암호화한 뒤에는 3회 모두 실패했습니다. 실패한 단계는 `vmrun`의 로그에 나옵니다.

```
SNAPSHOT: SnapshotConfigInfoReadEx: Unable to unlock dict from '<vm>.vmx'.
SNAPSHOT: Snapshot_Consolidate failed: Dictionary problem (6)
```

그 뒤에도 게스트의 파일은 멀쩡했습니다(1회 확인). 남은 디스크 파일은 지우지 마세요. 같은 문서의 3번에 더 있습니다.

### 그 밖에

- 암호화되지 않은 VM은 `vmrun`에 아무 암호나 줘도 열립니다. 그래서 암호 저장 스크립트가 틀린 암호도 "확인됨"으로 받아들였습니다. 이제는 암호 없이 열리는 VM이면 저장하지 않고 멈춥니다 ([PR 43](https://github.com/Perk31e/vm-agent-bridge/pull/43)). 확인 절차를 만들 때는 틀린 값이 정말 거부되는지도 봐야 합니다.
- `vmrun`은 비밀번호를 명령줄로만 받습니다. 실행되는 동안 프로세스 목록에 보이므로 다른 곳에서 쓰지 않는 비밀번호를 씁니다.
- `vmrun start ... gui`가 끝나도 VMware 창이 출력 통로를 붙잡고 있어서, 호출한 프로그램이 창을 닫을 때까지 멈췄습니다. 출력을 파일로 받아 해결했습니다.
- 새로 만든 게스트는 첫 부팅 중에 11이 나올 수 있습니다. 계정이 아직 만들어지지 않아서입니다.
- Mac에는 `timeout` 명령이 없어서 `status`가 제한 없이 기다릴 수 있었습니다. 이제 macOS에 있는 `perl`로 시간을 제한합니다.
- Fusion은 처음 한 번 디스크 이미지에서 바로 열어야 합니다. `/Applications`에 먼저 복사하고 그 복사본을 열었더니 빈 폴더만 남았습니다.
- Linux의 `vmrun`은 답 앞에 `[AppLoader] ...`와 `An up-to-date "libaio" ...` 두 줄을 붙입니다. 출력을 읽을 때 걸러야 합니다.

## Hyper-V

### 9. 막 켜진 게스트는 맞는 비밀번호도 거부

PowerShell Direct(네트워크 없이 Hyper-V 게스트에 접속하는 기능)는 이런 때 맞는 비밀번호에도 이렇게 답합니다.

```
The credential is invalid.
```

**막 켜진 뒤 (확인).** 맞는 비밀번호로 몇 초마다 새로 로그인하면서 재시작해 봤습니다.

| 재시작 방법 | 거부된 횟수 |
|---|---|
| `Restart-VM -Force` (강제) | 8회 중 7회 |
| `Stop-VM` 뒤 `Start-VM` | 2회 중 1회 |
| 게스트 안에서 `shutdown /r` | 2회 중 0회 |

전에는 게스트가 꺼지는 중에도 같은 답을 받았습니다. 다시 해 봤을 때는 나오지 않아서, 종료와 관계있다는 것은 **추측**입니다.

켜지고 3~10초 사이에 시작한 로그인이 거부됐고, 답은 늦으면 46초쯤에 왔습니다. 게스트의 보안 기록(이벤트 4625)과 로그인 실패 횟수에는 아무것도 남지 않았습니다. 게스트가 비밀번호를 틀렸다고 판단한 것이 아닙니다. 그런데 호스트가 받는 오류는 정말로 틀린 비밀번호일 때와 모든 항목이 같아서, 오류만 보고는 구분할 수 없습니다.

**해결.** 거부되면 다시 로그인하지 않고 VM을 10초 동안 지켜봅니다. 꺼지거나 재시작하면 13입니다. 켜진 지 90초가 지나지 않았을 때의 거부도 13입니다. 나머지는 11입니다. 종료가 10초보다 오래 걸리면 여전히 11이 나올 수 있습니다.

**조심할 점**
- 13이 나오면 1분쯤 뒤에 한 번만 더 해 봅니다. 비밀번호가 정말 틀렸다면 시도할 때마다 계정 잠금에 가까워집니다.
- `Restart-VM -Force`는 전원을 껐다 켜는 것과 같습니다. 설치 직후에 썼더니 막 설치한 WSL이 망가졌습니다. 재시작에는 래퍼의 `reboot`를 씁니다.
- 로그인을 하나씩 차례로 시도했을 때는 3회 재시작에서 한 번도 나오지 않았습니다. 호출 하나가 30초씩 걸려 그 순간을 놓친 것입니다. 시험 방법 때문에 문제가 없어 보일 수 있습니다.

## Windows 게스트

### 10. 로그인은 돼도 그 계정의 레지스트리는 로드되지 않음

**증상.** 아무도 로그온하지 않은 VMware 게스트에서 `status`와 `job`은 되는데 WSL은 실패했습니다.

```
Wsl/E_ACCESSDENIED
Wsl/Service/WSL_E_DISTRO_NOT_FOUND
```

**원인.** WSL 배포판은 계정별 레지스트리(`HKCU`)에 등록됩니다. 로그온한 사람이 없을 때 `job`으로 보면 `HKCU`가 그 계정이 아니라 공용 `.DEFAULT`를 가리킵니다 (VMware와 VirtualBox에서 확인).

```
account=VAB-VMW-SH\vabsh sid=<SID> session=0
own hive HKU\SID loaded=False
HKCU\Software real key: \REGISTRY\USER\.DEFAULT\Software
```

Hyper-V 게스트에서 레지스트리를 로드하지 않고 실행하니 두 오류가 그대로 나왔습니다. 관리자 권한이 없으면 `E_ACCESSDENIED`, 있으면 `WSL_E_DISTRO_NOT_FOUND`였습니다 (확인). 처음 문제가 난 VMware 게스트는 남아 있지 않아, 같은 원인이라는 것은 **추측**입니다.

**해결.** S4U 예약 작업으로 실행합니다. 비밀번호를 저장하지 않고, 로그온하지 않아도 그 계정으로 실행되는 작업입니다. 다른 VMware 게스트에서 `job`으로 직접 실행하면 실패하던 WSL이 S4U 작업으로는 0으로 끝났습니다.

2027-01-02에 VMware 게스트를 재시작한 직후 다시 확인했습니다. `job`에서는 그 계정의 배포판이 보이지 않았고(2회 중 2회), S4U 작업에서는 보이고 실행됐습니다.

WSL 2는 Hyper-V 게스트에서 확인했습니다. 아무도 로그온하지 않아도 관리자 계정이면 `job`과 S4U 작업 모두 됐고, S4U 작업으로 10분 동안 실행한 것도 정상으로 끝났습니다. VM의 중첩 가상화를 켜야 합니다.

**조심할 점**
- S4U 작업이 끝나고 60초가 지나도 레지스트리는 로드된 채였습니다. 그래서 직전에 무엇을 실행했는지에 따라 `job`의 결과가 달라질 수 있습니다.
- VMware에서 관리자 계정의 `job`은 `HKCU`에 쓰기가 됩니다. 값은 `.DEFAULT`에 들어가서, 성공한 것처럼 보이지만 계정에는 없습니다.
- 관리자 계정의 S4U 작업은 `-RunLevel Limited`로 등록해도 관리자 권한으로 실행됩니다.

### 11. S4U 작업은 관리자 권한으로 실행한 프로세스만 등록할 수 있음

```
as=<host>\vabstd elevated=False session=0
## S4U
  REFUSED
  text: Access is denied.
  FQID: HRESULT 0x80070005,Register-ScheduledTask
## Interactive
  REGISTERED logon=Interactive user=vabstd level=Limited
```

관리자 계정이라도 권한을 올리지 않은 프로세스에서는 똑같이 거부됩니다. 일반 계정의 S4U 작업은 관리자가 대신 등록해야 합니다. 이때 그 계정의 비밀번호가 필요하므로, 이 도구로는 하지 않습니다.

## Linux와 libvirt

### 12. 번역된 출력을 읽지 못함

호스트의 언어가 한국어이면 `virsh`는 VM의 상태를 한국어로 출력합니다. 래퍼는 `running`이라는 단어를 찾다가, 켜진 게스트를 꺼졌다고 판단했습니다. `LC_ALL=C`를 붙여 호출하면 영어로 나옵니다. 다른 프로그램의 출력을 읽을 때는 언어부터 고정합니다.

### 13. 한글 파일 이름

```
failed to parse JSON: invalid utf-8 string
```

**원인 (확인).** libvirt가 JSON을 읽을 때 쓰는 json-c 0.18의 버그입니다. 제어 문자를 막는 검사가 한글 바이트를 음수로 계산해 제어 문자로 잘못 봅니다. [json-c에서는 고쳐졌지만](https://github.com/json-c/json-c/issues/875) Ubuntu 26.04의 패키지(0.18+ds-3)에는 수정이 없습니다. json-c 0.17과 최신 소스는 한글을 받았고, 언어 설정(`LC_ALL`)과는 관계가 없었습니다.

**해결.** 래퍼가 글자를 `\uXXXX`로 바꿔 보냅니다.

### 그 밖에

- Linux 게스트에서 `run`은 스크립트를 `/bin/sh`로 실행합니다. bash 문법을 쓴 스크립트가 2로 끝나 래퍼의 오류로 오해했습니다. `job`은 스크립트 첫 줄에 적힌 프로그램으로 실행합니다.

## 스크립트 작성

### 14. Windows PowerShell 5.1과 7은 다름

`$ErrorActionPreference = 'Stop'`인 상태에서 외부 프로그램의 stderr를 `2>&1`로 받으면, 5.1은 stderr의 첫 줄에서 스크립트를 1로 끝냅니다. 그 프로그램의 종료 코드를 읽을 기회가 없습니다. 7에서는 이런 일이 없습니다. 호출하는 동안만 `Continue`로 바꾸고, 시험은 두 버전에서 모두 실행합니다.

### 그 밖에

- bash는 `if`, `||`, `$( )` 안에서 `set -e`를 끕니다. 그래서 비밀번호 읽기가 실패했는데도 빈 비밀번호로 로그인을 시도한 적이 있습니다.
- 로그인이 거부되면 한 번에서 멈춥니다. 명령 하나가 여러 번 로그인하면 계정이 잠길 수 있습니다.
- `job`은 실행하기 전에 게스트의 예전 로그를 표시용 글로 덮어씁니다. 그러지 않으면 시작하지도 못한 작업이 지난번 결과를 돌려줍니다.

## 중첩 가상화

### 15. Hyper-V VM 안의 Linux에서 VMware 실행

Microsoft가 지원하지 않는 구성입니다.

VM이 두 겹인 구성입니다: Windows 컴퓨터(Hyper-V) 안에 Ubuntu VM이 있고, 그 Ubuntu 안에서 VMware가 다시 게스트를 실행합니다.

**느림 (확인).** 첫 부팅에 8~13분, 호출 하나에 30~80초가 걸렸습니다. Windows 컴퓨터에서 Hyper-V의 성능 수치를 측정해 보니, Ubuntu VM의 가장 바쁜 가상 CPU가 실제 작업에 쓴 시간은 8~13%뿐이었습니다. 81~89%는 Hyper-V가 VM을 관리하는 데 썼습니다.

**느린 이유 (추측).** VMware가 메모리 주소 변환표를 계속 무효로 만들고, Hyper-V가 그때마다 다시 채우는 것으로 보입니다. 처음에는 CPU 가상화 명령을 처리하느라 느리다고 짐작했습니다. 하지만 측정해 보니 그 명령은 1초에 50번 이하로 적어서, 짐작이 틀렸음을 알았습니다.

**리셋 (한 번).**
1. 처음 켰을 때 VMware가 약 6분 뒤 멈췄습니다. Ubuntu는 괜찮았습니다.

```
MONITOR PANIC: vcpu-0:VM-entry failed; VMCS valid (error code 7)
```

2. 두 번째로 켜고 약 35초 뒤 Ubuntu VM 전체가 리셋됐습니다. Hyper-V 이벤트 18560에는 가상 CPU의 복구할 수 없는 오류(triple fault)로 기록됐습니다. VMware가 원인이라는 것은 시각이 겹친 데서 나온 **추측**입니다.

같은 날 나중에는 몇 시간 동안 문제없이 실행됐습니다. 항상 멈추는 것은 아니지만 느리고 위험하므로, 이런 환경에서는 KVM을 씁니다.

## 더 자세한 기록 (영어)

- [known-issues.md](known-issues.md)
- [backends.md](backends.md)
