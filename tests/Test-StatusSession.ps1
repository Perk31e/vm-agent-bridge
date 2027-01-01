# The "Session" line of status (Windows guest): the parsers in lib/common.ps1, then
# vmrun-guest.ps1 and vbox-guest.ps1 with a fake vmrun and a fake VBoxManage.
# No VM and no real credential is used. The process and tasklist lines are written in the form
# of the vmrun manual and of "tasklist /fo csv"; they were not captured through a hypervisor.
# hyperv-guest.ps1 is not covered: it needs Hyper-V.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\common.ps1')
$isWin = $env:OS -eq 'Windows_NT'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('vab-session-' + [Guid]::NewGuid().ToString('N'))
$ps = (Get-Process -Id $PID).Path
$vars = 'VM_AGENT_BRIDGE_CONFIG', 'VBOXMANAGE', 'VMRUN', 'FAKE_LOG', 'FAKE_OUT', 'FAKE_FAIL'
$old = @{}; foreach ($v in $vars) { $old[$v] = [Environment]::GetEnvironmentVariable($v) }
$script:failed = 0

function Assert-Equal([string]$Name, [string]$Expected, [string]$Actual) {
    if ($Expected -ceq $Actual) { Write-Host "PASS: $Name" }
    else { Write-Host "FAIL: $Name`n  expected: $Expected`n  actual:   $Actual"; $script:failed++ }
}
function Invoke-Status([string]$Wrapper) {
    # Returns the exit code, the Session line ('' when there is none) and the number of fake calls.
    [IO.File]::WriteAllText($env:FAKE_LOG, '')
    $ErrorActionPreference = 'Continue'
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $Wrapper status 2>&1 | Out-String
    $code = $LASTEXITCODE
    $line = @($out -split "`r?`n" | Where-Object { $_ -like 'Session*' }) -join '|'
    $n = @([IO.File]::ReadAllLines($env:FAKE_LOG) | Where-Object { $_.Trim() }).Count
    return "$code;$line;$n"
}
function Write-Config([string]$Backend, [string]$Vm, [string]$GuestOS) {
    @{ backend = $Backend; vm = $Vm; guestOS = $GuestOS; guestWorkDir = 'C:\w'; credDir = $dir
       profiles = @{ user = @{ username = 'u'; store = 'dpapi'; ref = 'd.cred' } } } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $env:VM_AGENT_BRIDGE_CONFIG -Encoding UTF8
}

$none = 'none (no explorer.exe: nobody is logged on to the desktop)'
$sys = 'pid=4, owner=NT AUTHORITY\SYSTEM, cmd=System'

Assert-Equal 'process list: the owners of explorer.exe, each once' 'explorer.exe runs as PC\ann, PC\bob' (
    Get-VabSessionFromProcessList @('Process list: 4', $sys, 'pid=5012, owner=PC\bob, cmd=C:\Windows\Explorer.EXE',
        'pid=600, owner=PC\bob, cmd="C:\Windows\explorer.exe" /factory,{x}', 'pid=700, owner=PC\ann, cmd=explorer.exe'))
Assert-Equal 'process list: none without an explorer.exe from the Windows folder' $none (
    Get-VabSessionFromProcessList @($sys, 'pid=9, owner=PC\bob, cmd=C:\tools\notepad.exe C:\Windows\explorer.exe',
        'pid=10, owner=PC\bob, cmd=C:\Users\bob\explorer.exe', 'pid=11, owner=PC\bob, cmd=C:\Windows\explorer.exe.bak'))
Assert-Equal 'process list: explorer.exe without an owner' 'explorer.exe runs (its owner is not shown to this account)' (
    Get-VabSessionFromProcessList @('pid=5012, owner=, cmd=C:\Windows\explorer.exe'))
Assert-Equal 'process list: a single line is enough' 'explorer.exe runs as PC\bob' (
    Get-VabSessionFromProcessList 'pid=5012, owner=PC\bob, cmd=C:\Windows\explorer.exe')
Assert-Equal 'process list: unknown without process lines' 'unknown (the process list has no "pid=" lines)' (
    Get-VabSessionFromProcessList @('Process list: 0'))
Assert-Equal 'tasklist: the sessions of explorer.exe' 'explorer.exe runs in session Console (#1), RDP-Tcp#0 (#2)' (
    Get-VabSessionFromTasklist @('"explorer.exe","5012","Console","1","123,456 K"', '"Explorer.EXE","6100","RDP-Tcp#0","2","99,000 K"'))
Assert-Equal 'tasklist: none for the information line' $none (
    Get-VabSessionFromTasklist @('INFO: No tasks are running which match the specified criteria.'))
Assert-Equal 'tasklist: none for no output' $none (Get-VabSessionFromTasklist @())
Assert-Equal 'owners: none for an empty list' $none (Format-VabSession @())

try {
    New-Item -ItemType Directory -Path $dir | Out-Null
    New-Object System.Management.Automation.PSCredential('u', (ConvertTo-SecureString 'dummy' -AsPlainText -Force)) |
        Export-Clixml -LiteralPath (Join-Path $dir 'd.cred')
    $env:VM_AGENT_BRIDGE_CONFIG = Join-Path $dir 'config.json'
    $env:FAKE_LOG = Join-Path $dir 'calls.txt'
    $env:FAKE_OUT = Join-Path $dir 'out.txt'
    $vmx = if ($isWin) { 'C:\fake\x.vmx' } else { '/fake/x.vmx' }

    # Fake vmrun: "list" names the VM, checkToolsState says running, listProcessesInGuest prints
    # the file FAKE_OUT. Fake VBoxManage: whoami answers, tasklist prints FAKE_OUT or fails.
    $vmrun = Join-Path $dir $(if ($isWin) { 'vmrun.cmd' } else { 'vmrun' })
    $vbox = Join-Path $dir $(if ($isWin) { 'vbox.cmd' } else { 'vbox' })
    if ($isWin) {
        # -T ws <command> ...   or   -T ws -gu u -gp pw <command> ...
        [IO.File]::WriteAllText($vmrun, "@echo off`r`n>>`"%FAKE_LOG%`" echo %3 %7`r`nif `"%3`"==`"list`" echo $vmx`r`nif `"%3`"==`"checkToolsState`" echo running`r`nif `"%7`"==`"listProcessesInGuest`" type `"%FAKE_OUT%`"`r`nexit /b 0`r`n")
        # guestcontrol v run --username u --passwordfile f --wait-stdout -- <exe> ... (after two shifts: %8). As the real one, whoami refuses an argument.
        [IO.File]::WriteAllText($vbox, "@echo off`r`nif not `"%1`"==`"showvminfo`" goto guest`r`necho VMState=`"running`"`r`necho GuestAdditionsRunLevel=2`r`nexit /b 0`r`n:guest`r`nshift`r`nshift`r`n>>`"%FAKE_LOG%`" echo %8`r`nif /i `"%~nx8`"==`"whoami.exe`" (if `"%9`"==`"`" (echo pc\u) else exit /b 33)`r`nif /i not `"%~nx8`"==`"tasklist.exe`" exit /b 0`r`nif defined FAKE_FAIL (>&2 echo VBoxManage: error: fake refuses tasklist& exit /b 1)`r`ntype `"%FAKE_OUT%`"`r`nexit /b 0`r`n")
    } else {
        [IO.File]::WriteAllText($vmrun, "#!/bin/sh`necho `"`$3 `$7`" >> `"`$FAKE_LOG`"`n[ `"`$3`" != list ] || echo '$vmx'`n[ `"`$3`" != checkToolsState ] || echo running`n[ `"`$7`" != listProcessesInGuest ] || cat `"`$FAKE_OUT`"`nexit 0`n")
        [IO.File]::WriteAllText($vbox, "#!/bin/sh`nif [ `"`$1`" = showvminfo ]; then echo 'VMState=`"running`"'; echo GuestAdditionsRunLevel=2; exit 0; fi`nshift 2`necho `"`$8`" >> `"`$FAKE_LOG`"`ncase `"`$8`" in *whoami.exe) [ `$# = 8 ] || exit 33; echo 'pc\u' ;; *tasklist.exe) if [ -n `"`$FAKE_FAIL`" ]; then echo 'VBoxManage: error: fake refuses tasklist' >&2; exit 1; fi; cat `"`$FAKE_OUT`" ;; esac`nexit 0`n")
        & chmod +x $vmrun $vbox
    }

    $env:VMRUN = $vmrun
    $w = Join-Path $PSScriptRoot '../backends/vmware/vmrun-guest.ps1'
    Write-Config 'vmware' $vmx 'windows'
    [IO.File]::WriteAllLines($env:FAKE_OUT, [string[]]@('Process list: 2', $sys, 'pid=5012, owner=PC\bob, cmd=C:\Windows\Explorer.EXE'))
    Assert-Equal 'vmrun status: Session line, exit 0, no call beyond the three probes' '0;Session   : explorer.exe runs as PC\bob;3' (Invoke-Status $w)
    [IO.File]::WriteAllLines($env:FAKE_OUT, [string[]]@('Process list: 1', $sys))
    Assert-Equal 'vmrun status: Session none, exit 0' "0;Session   : $none;3" (Invoke-Status $w)
    Write-Config 'vmware' $vmx 'linux'
    Assert-Equal 'vmrun status: no Session line for a Linux guest' '0;;3' (Invoke-Status $w)

    $env:VBOXMANAGE = $vbox
    $w = Join-Path $PSScriptRoot '../backends/virtualbox/vbox-guest.ps1'
    Write-Config 'virtualbox' 'v' 'windows'
    [IO.File]::WriteAllLines($env:FAKE_OUT, [string[]]@('"explorer.exe","5012","Console","1","123,456 K"'))
    Assert-Equal 'vbox status: Session line, exit 0, two guest calls' '0;Session   : explorer.exe runs in session Console (#1);2' (Invoke-Status $w)
    [IO.File]::WriteAllLines($env:FAKE_OUT, [string[]]@('INFO: No tasks are running which match the specified criteria.'))
    Assert-Equal 'vbox status: Session none, exit 0' "0;Session   : $none;2" (Invoke-Status $w)
    $env:FAKE_FAIL = '1'
    Assert-Equal 'vbox status: Session unknown when tasklist fails, still exit 0' '0;Session   : unknown (tasklist in the guest failed: VBoxManage: error: fake refuses tasklist);2' (Invoke-Status $w)
    $env:FAKE_FAIL = $null
    Write-Config 'virtualbox' 'v' 'linux'
    Assert-Equal 'vbox status: no Session line and one guest call for a Linux guest' '0;;1' (Invoke-Status $w)

    $parseErrors = @()
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $PSScriptRoot '..\backends\hyperv\hyperv-guest.ps1'), [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count) { Write-Host "FAIL: hyperv-guest.ps1 syntax`n$($parseErrors | Out-String)"; $script:failed++ }
    else { Write-Host 'PASS: hyperv-guest.ps1 syntax (its Session line is not run here).' }
} finally {
    foreach ($v in $vars) { [Environment]::SetEnvironmentVariable($v, $old[$v]) }
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
