# Exit codes of vbox-guest.ps1 and vmrun-guest.ps1 with a fake VBoxManage and a fake vmrun.
# No VM and no real credential is used. Run it with Windows PowerShell 5.1: that version turns
# stderr of a program into terminating errors, which once made every failure exit with 1.
$ErrorActionPreference = 'Stop'
$isWin = $env:OS -eq 'Windows_NT'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('vab-exit-' + [Guid]::NewGuid().ToString('N'))
$ps = (Get-Process -Id $PID).Path
$vars = 'VM_AGENT_BRIDGE_CONFIG', 'VBOXMANAGE', 'VMRUN', 'FAKE_LOG', 'FAKE_STATE', 'FAKE_SUB', 'FAKE_ERR', 'FAKE_RC', 'FAKE_JOBLOG', 'FAKE_DEST', 'FAKE_TOOLS', 'FAKE_VMX', 'FAKE_HANG', 'VM_AGENT_BRIDGE_STATUS_TIMEOUT', 'FAKE_TOOLSLOG', 'FAKE_STOPS'
$old = @{}; foreach ($v in $vars) { $old[$v] = [Environment]::GetEnvironmentVariable($v) }
$script:failed = 0

function Invoke-Case([string]$Name, [int]$Expected, [int]$Calls, [string]$Wrapper, [string[]]$Arguments, [hashtable]$Fake = @{}) {
    # Calls: expected number of calls that log in; -1 = do not check.
    foreach ($v in 'FAKE_STATE', 'FAKE_SUB', 'FAKE_ERR', 'FAKE_RC', 'FAKE_TOOLS', 'FAKE_HANG') { [Environment]::SetEnvironmentVariable($v, $Fake[$v]) }
    [IO.File]::WriteAllText($env:FAKE_LOG, '')
    $ErrorActionPreference = 'Continue'
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $Wrapper @Arguments 2>&1 | Out-String
    $code = $LASTEXITCODE
    $script:lastOut = $out
    $n = @([IO.File]::ReadAllLines($env:FAKE_LOG) | Where-Object { $_.Trim() }).Count
    if ($code -eq $Expected -and ($Calls -lt 0 -or $n -eq $Calls)) { Write-Host "PASS: $Name" }
    else { Write-Host "FAIL: $Name - exit $code (expected $Expected), $n login call(s) (expected $Calls)`n$out"; $script:failed++ }
}
function Test-Logged([string]$Name, [string]$Pattern) {
    # Looks at the calls of the last Invoke-Case.
    $log = [IO.File]::ReadAllText($env:FAKE_LOG)
    if ($log -match $Pattern) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name`n$log"; $script:failed++ }
}
function Test-HardReset([string]$Name, [bool]$Expected) {
    # Looks at the output of the last Invoke-Case.
    if (($script:lastOut -match 'NOT graceful') -eq $Expected) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name`n$script:lastOut"; $script:failed++ }
}
function Write-Config([string]$Backend, [string]$Vm) {
    @{ backend = $Backend; vm = $Vm; guestOS = 'windows'; guestWorkDir = 'C:\w'; credDir = $dir
       profiles = @{ user = @{ username = 'u'; store = 'dpapi'; ref = 'd.cred' } } } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $env:VM_AGENT_BRIDGE_CONFIG -Encoding UTF8
}

try {
    New-Item -ItemType Directory -Path $dir | Out-Null
    New-Object System.Management.Automation.PSCredential('u', (ConvertTo-SecureString 'dummy' -AsPlainText -Force)) |
        Export-Clixml -LiteralPath (Join-Path $dir 'd.cred')
    $env:VM_AGENT_BRIDGE_CONFIG = Join-Path $dir 'config.json'
    $env:FAKE_LOG = Join-Path $dir 'calls.txt'
    $env:FAKE_JOBLOG = Join-Path $dir 'prepared.txt'
    [IO.File]::WriteAllText($env:FAKE_JOBLOG, "hi`r`nRC=9 `r`n")
    New-Item -ItemType Directory -Path (Join-Path $dir 'jobs') | Out-Null
    $env:FAKE_DEST = Join-Path (Join-Path $dir 'jobs') 'a.log'
    $job = Join-Path $dir 'a.cmd'; [IO.File]::WriteAllText($job, "@exit /b 9`r`n")

    # Both fakes: the sub command named in FAKE_SUB (or any, when it is empty) fails with the text
    # FAKE_ERR on stderr and the code FAKE_RC. The log of a job is always the prepared one.
    $vbox = Join-Path $dir $(if ($isWin) { 'vbox.cmd' } else { 'vbox' })
    $vmrun = Join-Path $dir $(if ($isWin) { 'vmrun.cmd' } else { 'vmrun' })
    if ($isWin) {
        $fail = "if not defined FAKE_ERR goto ok`r`nif not defined FAKE_SUB goto bad`r`nif not `"%FAKE_SUB%`"==`"%SUB%`" goto ok`r`n:bad`r`n>&2 echo %FAKE_ERR%`r`nexit /b %FAKE_RC%`r`n:ok`r`n"
        $copy = 'copy /y "%FAKE_JOBLOG%" "%FAKE_DEST%" >nul'
        [IO.File]::WriteAllText($vbox, "@echo off`r`nif not `"%1`"==`"showvminfo`" goto guest`r`nif `"%FAKE_STATE%`"==`"locked`" (>&2 echo VBoxManage: error: An unexpected process has tried to lock the machine, while only the process started by LaunchVMProcess is allowed& exit /b 1)`r`nif `"%FAKE_STATE%`"==`"busy`" (>&2 echo VBoxManage: error: The machine 'v' already has a lock request pending& exit /b 1)`r`nif `"%FAKE_STATE%`"==`"missing`" (>&2 echo VBoxManage: error: Could not find a registered machine& exit /b 1)`r`nif `"%FAKE_STATE%`"==`"gap`" (echo VMState=`"poweroff`"& echo SessionName=`"GUI/Qt`"& exit /b 0)`r`necho VMState=`"%FAKE_STATE%`"`r`nif `"%FAKE_STATE%`"==`"running`" echo GuestAdditionsRunLevel=2`r`nexit /b 0`r`n:guest`r`nset `"SUB=%3`"`r`n>>`"%FAKE_LOG%`" echo %SUB% %*`r`nif `"%FAKE_HANG% %SUB%`"==`"1 run`" ping -n 20 127.0.0.1 >nul`r`n${fail}if `"%SUB%`"==`"copyfrom`" $copy`r`nexit /b 0`r`n")
        # -T ws <command> ... without a login, -T ws -gu u -gp pw <command> ... with one
        [IO.File]::WriteAllText($vmrun, "@echo off`r`nif `"%3`"==`"list`" (if not `"%FAKE_STATE%`"==`"off`" echo %FAKE_VMX%)& if `"%3`"==`"list`" exit /b 0`r`nif `"%3`"==`"checkToolsState`" (echo %FAKE_TOOLS%& exit /b 0)`r`nif `"%3`"==`"reset`" (if `"%FAKE_STATE%`"==`"hard`" echo vmx VMAutomation_Reset. Trying hard reset>> `"%FAKE_TOOLSLOG%`")& if `"%3`"==`"reset`" exit /b 0`r`nset `"SUB=%7`"`r`n>>`"%FAKE_LOG%`" echo %SUB% %*`r`nif `"%FAKE_HANG%`"==`"%SUB%`" (type `"%FAKE_STOPS%`" >> `"%FAKE_TOOLSLOG%`"& ping -n 25 127.0.0.1 >nul)`r`n${fail}if `"%SUB%`"==`"directoryExistsInGuest`" echo The directory exists.`r`nif `"%SUB%`"==`"copyFileFromGuestToHost`" $copy`r`nexit /b 0`r`n")
    } else {
        $fail = "if [ -n `"`$FAKE_ERR`" ] && { [ -z `"`$FAKE_SUB`" ] || [ `"`$FAKE_SUB`" = `"`$SUB`" ]; }; then echo `"`$FAKE_ERR`" >&2; exit `$FAKE_RC; fi`n"
        $copy = 'cp "$FAKE_JOBLOG" "$FAKE_DEST"'
        [IO.File]::WriteAllText($vbox, "#!/bin/sh`nif [ `"`$1`" = showvminfo ]; then case `"`$FAKE_STATE`" in gap) printf 'VMState=`"poweroff`"\nSessionName=`"GUI/Qt`"\n'; exit 0 ;; locked) echo 'VBoxManage: error: An unexpected process has tried to lock the machine, while only the process started by LaunchVMProcess is allowed' >&2; exit 1 ;; busy) echo 'VBoxManage: error: The machine already has a lock request pending' >&2; exit 1 ;; missing) echo 'VBoxManage: error: Could not find a registered machine' >&2; exit 1 ;; esac; echo `"VMState=\`"`$FAKE_STATE\`"`"; [ `"`$FAKE_STATE`" != running ] || echo GuestAdditionsRunLevel=2; exit 0; fi`nSUB=`$3; printf '%s\n' `"`$SUB `$*`" >> `"`$FAKE_LOG`"`n[ `"`$FAKE_HANG `$SUB`" != '1 run' ] || exec sleep 20`n${fail}[ `$SUB != copyfrom ] || $copy`n")
        [IO.File]::WriteAllText($vmrun, "#!/bin/sh`ncase `$3 in list) [ `"`$FAKE_STATE`" = off ] || printf '%s\n' `"`$FAKE_VMX`"; exit 0;; checkToolsState) echo `"`$FAKE_TOOLS`"; exit 0;; reset) [ `"`$FAKE_STATE`" != hard ] || echo 'vmx VMAutomation_Reset. Trying hard reset' >> `"`$FAKE_TOOLSLOG`"; exit 0;; esac`nSUB=`$7; printf '%s\n' `"`$SUB `$*`" >> `"`$FAKE_LOG`"`n[ `"`$FAKE_HANG`" != `"`$SUB`" ] || { cat `"`$FAKE_STOPS`" >> `"`$FAKE_TOOLSLOG`"; exec sleep 25; }`n${fail}[ `$SUB != directoryExistsInGuest ] || echo 'The directory exists.'`n[ `$SUB != copyFileFromGuestToHost ] || $copy`n")
        & chmod +x $vbox $vmrun
    }

    $env:VBOXMANAGE = $vbox
    $w = Join-Path $PSScriptRoot '../backends/virtualbox/vbox-guest.ps1'
    Write-Config 'virtualbox' 'v'
    $refused = @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: The specified user was not able to logon on guest'; FAKE_RC = '1' }
    Invoke-Case 'vbox status: 0 (the login probe, then the Session line of a Windows guest)' 0 2 $w @('status') @{ FAKE_STATE = 'running' }
    Invoke-Case 'vbox status: 10 when the VM is off' 10 0 $w @('status') @{ FAKE_STATE = 'poweroff' }
    Invoke-Case 'vbox status: 13 without a login while the VM is starting' 13 0 $w @('status') @{ FAKE_STATE = 'starting' }
    Invoke-Case 'vbox status: 13 without a login while the VM is being restored' 13 0 $w @('status') @{ FAKE_STATE = 'restoring' }
    Invoke-Case 'vbox status: 13 for poweroff with a SessionName' 13 0 $w @('status') @{ FAKE_STATE = 'gap' }
    Invoke-Case 'vbox status: 13 while showvminfo is refused during a start' 13 0 $w @('status') @{ FAKE_STATE = 'locked' }
    Invoke-Case 'vbox status: 13 while another VBoxManage call holds the lock' 13 0 $w @('status') @{ FAKE_STATE = 'busy' }
    Invoke-Case 'vbox run: 13 while another VBoxManage call holds the lock' 13 0 $w @('run', '/tmp/x.sh') @{ FAKE_STATE = 'busy' }
    Invoke-Case 'vbox status: 1 for an unknown VM' 1 0 $w @('status') @{ FAKE_STATE = 'missing' }
    Invoke-Case 'vbox status: 11 for a refused login' 11 1 $w @('status') $refused
    Invoke-Case 'vbox status: 13 when the guest service is not ready' 13 1 $w @('status') @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: The guest execution service is not ready yet'; FAKE_RC = '1' }
    Invoke-Case 'vbox job: 11 after one refused login' 11 1 $w @('job', $job) $refused
    Invoke-Case 'vbox push: 11 after one refused login' 11 1 $w @('push', $job, 'C:\w') $refused
    Invoke-Case "vbox job: the script's code, although mkdir failed" 9 6 $w @('job', $job) @{ FAKE_STATE = 'running'; FAKE_SUB = 'mkdir'; FAKE_ERR = 'VBoxManage: error: already exists'; FAKE_RC = '1' }
    Invoke-Case "vbox push: VBoxManage's own code" 5 2 $w @('push', $job, 'C:\w') @{ FAKE_STATE = 'running'; FAKE_SUB = 'copyto'; FAKE_ERR = 'VBoxManage: error: disk full'; FAKE_RC = '5' }

    foreach ($a in @('push', $job, 'C:\w'), @('pull', 'C:\w\a.cmd', $dir), @('run', 'C:\w\a.cmd'), @('reboot'), @('job', $job)) {
        Invoke-Case "vbox $($a[0]): 10 without a login when the VM is off" 10 0 $w $a @{ FAKE_STATE = 'poweroff' }
    }
    Invoke-Case 'vbox run: the guest code without the 32 that VBoxManage adds' 7 1 $w @('run', 'C:\w\a.cmd') @{ FAKE_STATE = 'running'; FAKE_SUB = 'run'; FAKE_ERR = 'x'; FAKE_RC = '39' }
    Invoke-Case 'vbox run: 11 after one refused login' 11 1 $w @('run', 'C:\w\a.cmd') $refused
    Invoke-Case 'vbox run -NoWait: 11 after one refused login' 11 1 $w @('run', 'C:\w\a.cmd', '-NoWait') $refused
    Invoke-Case 'vbox run: a .ps1' 0 1 $w @('run', 'C:\w\a.ps1') @{ FAKE_STATE = 'running' }
    Test-Logged 'vbox run: a .ps1 goes to powershell.exe' 'powershell\.exe "?-NoProfile -ExecutionPolicy Bypass -File C:\\w\\a\.ps1'
    Invoke-Case 'vbox run: a .cmd' 0 1 $w @('run', 'C:\w\a.cmd') @{ FAKE_STATE = 'running' }
    Test-Logged 'vbox run: a .cmd goes to cmd.exe' 'cmd\.exe "?/c C:\\w\\a\.cmd'
    Invoke-Case 'vbox reboot: through the Guest Additions, no guest login' 0 1 $w @('reboot') @{ FAKE_STATE = 'running' }
    Invoke-Case 'vbox reboot: a program in the guest when VBoxManage refuses' 0 2 $w @('reboot') @{ FAKE_STATE = 'running'; FAKE_SUB = 'reboot'; FAKE_ERR = 'x'; FAKE_RC = '2' }
    Invoke-Case 'vbox run: 126 for a guest code above 93' 126 1 $w @('run', 'C:\w\a.cmd') @{ FAKE_STATE = 'running'; FAKE_SUB = 'run'; FAKE_ERR = 'x'; FAKE_RC = '126' }
    Invoke-Case 'vbox status: 13 while the guest service comes up' 13 1 $w @('status') @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: Error starting guest session (current status is: error)'; FAKE_RC = '1' }
    Invoke-Case 'vbox status: 13 while the guest shuts down' 13 1 $w @('status') @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: Waiting for guest process failed: -1073741502'; FAKE_RC = '1' }
    $starting = @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: Error starting guest session (current status is: starting)'; FAKE_RC = '1' }
    foreach ($a in @('push', $job, 'C:\w'), @('pull', 'C:\w\a.cmd', $dir), @('run', 'C:\w\a.cmd'), @('job', $job)) {
        Invoke-Case "vbox $($a[0]): 13 after one call when the guest is not ready" 13 1 $w $a $starting
    }
    Invoke-Case 'vbox run: 13 while the guest process service restarts' 13 1 $w @('run', 'C:\w\a.cmd') @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: Waiting for guest process failed: VERR_DUPLICATE'; FAKE_RC = '1' }
    Invoke-Case "vbox job: the script's code counts, although the launcher call reported an error" 9 6 $w @('job', $job) @{ FAKE_STATE = 'running'; FAKE_SUB = 'run'; FAKE_ERR = 'VBoxManage: error: Error starting guest session (current status is: starting)'; FAKE_RC = '1' }
    $env:VM_AGENT_BRIDGE_STATUS_TIMEOUT = '2'
    Invoke-Case 'vbox status: 13 when the guest does not answer within the limit' 13 1 $w @('status') @{ FAKE_STATE = 'running'; FAKE_HANG = '1' }
    $env:VM_AGENT_BRIDGE_STATUS_TIMEOUT = $null
    $full = @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: Maximum number of concurrent guest sessions (32) reached'; FAKE_RC = '1' }
    Invoke-Case 'vbox status: 1, not 13, when all guest sessions are in use' 1 1 $w @('status') $full
    Invoke-Case 'vbox run: 1, not 13, when all guest sessions are in use' 1 1 $w @('run', 'C:\w\a.cmd') $full
    Invoke-Case 'vbox status: 1, not 11, for any other error' 1 1 $w @('status') @{ FAKE_STATE = 'running'; FAKE_ERR = 'VBoxManage: error: something else'; FAKE_RC = '1' }
    Invoke-Case 'vbox pull: 11 for a refused login' 11 1 $w @('pull', 'C:\w\a.cmd', $dir) $refused
    Invoke-Case 'vbox push: a second try when the destination is a folder with a dot' 1 3 $w @('push', $job, 'C:\my.dir') @{ FAKE_STATE = 'running'; FAKE_SUB = 'copyto'; FAKE_ERR = 'VBoxManage: error: Destination already exists and is a directory'; FAKE_RC = '1' }
    $odd = Join-Path $dir "$([char]0x00E4).cmd"; [IO.File]::WriteAllText($odd, "@exit /b 0`r`n")
    Invoke-Case 'vbox job: 1 without a login for a script name that is not ASCII' 1 0 $w @('job', $odd) @{ FAKE_STATE = 'running' }

    $env:VMRUN = $vmrun
    $w = Join-Path $PSScriptRoot '../backends/vmware/vmrun-guest.ps1'
    $env:FAKE_VMX = Join-Path $dir 'x.vmx'; [IO.File]::WriteAllText($env:FAKE_VMX, '')
    Write-Config 'vmware' $env:FAKE_VMX
    Invoke-Case 'vmrun status: 0 when Tools is running' 0 1 $w @('status') @{ FAKE_TOOLS = 'running' }
    Invoke-Case 'vmrun status: 0 when Tools says "installed" but the guest answers' 0 1 $w @('status') @{ FAKE_TOOLS = 'installed' }
    Invoke-Case 'vmrun status: 13 when Tools says "installed" and the guest does not answer' 13 1 $w @('status') @{ FAKE_TOOLS = 'installed'; FAKE_ERR = 'Error: The VMware Tools are not running in the virtual machine'; FAKE_RC = '255' }
    Invoke-Case 'vmrun status: 11 for a refused login' 11 1 $w @('status') @{ FAKE_TOOLS = 'installed'; FAKE_ERR = 'Error: Invalid user name or password for the guest OS'; FAKE_RC = '255' }
    Invoke-Case 'vmrun status: 13 without a login when the Tools state is unknown' 13 0 $w @('status') @{ FAKE_TOOLS = 'unknown' }
    Invoke-Case 'vmrun run: a .ps1' 0 1 $w @('run', 'C:\w\a.ps1') @{ FAKE_STATE = 'running' }
    Test-Logged 'vmrun run: a .ps1 goes to powershell.exe' 'cmd\.exe "?/c powershell\.exe -NoProfile -ExecutionPolicy Bypass -File C:\\w\\a\.ps1'
    Invoke-Case 'vmrun run: a .cmd' 0 1 $w @('run', 'C:\w\a.cmd') @{ FAKE_STATE = 'running' }
    Test-Logged 'vmrun run: a .cmd goes to cmd.exe' 'cmd\.exe "?/c C:\\w\\a\.cmd'
    Invoke-Case "vmrun job: the script's code" 9 -1 $w @('job', $job)
    Invoke-Case 'vmrun job: 11 after one refused login' 11 1 $w @('job', $job) @{ FAKE_ERR = 'Error: Invalid user name or password for the guest OS'; FAKE_RC = '255' }
    foreach ($a in @('push', $job, 'C:\w\a.cmd'), @('pull', 'C:\w\a.cmd', (Join-Path $dir 'p')), @('run', 'C:\w\a.cmd')) {
        Invoke-Case "vmrun $($a[0]): 11 after one refused login" 11 1 $w $a @{ FAKE_ERR = 'Error: Invalid user name or password for the guest OS'; FAKE_RC = '255' }
        Invoke-Case "vmrun $($a[0]): 13 when VMware Tools do not answer" 13 1 $w $a @{ FAKE_ERR = 'Error: The VMware Tools are not running in the virtual machine'; FAKE_RC = '255' }
        Invoke-Case "vmrun $($a[0]): 13 for the second Tools text" 13 1 $w $a @{ FAKE_ERR = 'Error: VMware Tools are not running in the guest'; FAKE_RC = '255' }
    }
    Invoke-Case 'vmrun status: 1, not 11, for any other error' 1 1 $w @('status') @{ FAKE_TOOLS = 'running'; FAKE_ERR = 'Error: The operation was canceled'; FAKE_RC = '255' }
    Invoke-Case "vmrun push: vmrun's own code" 5 1 $w @('push', $job, 'C:\w\a.cmd') @{ FAKE_ERR = 'Error: disk full'; FAKE_RC = '5' }

    foreach ($a in @('push', $job, 'C:\w\a.cmd'), @('pull', 'C:\w\a.cmd', (Join-Path $dir 'p')), @('run', 'C:\w\a.cmd'), @('reboot'), @('job', $job)) {
        Invoke-Case "vmrun $($a[0]): 10 without a login when the VM is off" 10 0 $w $a @{ FAKE_STATE = 'off' }
    }
    # VMware Tools stop while a guest program runs: vmrun never returns, the host's vmware.log tells.
    $env:FAKE_TOOLSLOG = Join-Path $dir 'vmware.log'; $env:FAKE_STOPS = Join-Path $dir 'stops.txt'
    $stop = '2027-01-02T01:{0}:48.990Z In(05) vmx TOOLS: appName=toolbox, oldStatus=1, status=0, guestInitiated=1.'
    $start = '2027-01-02T01:{0}:29.100Z In(05) vmx TOOLS: appName=toolbox, oldStatus=0, status=1, guestInitiated=0.'
    [IO.File]::WriteAllText($env:FAKE_TOOLSLOG, ($stop -f 3) + "`r`n" + ($start -f 4) + "`r`n")
    Invoke-Case 'vmrun run: 0 with an old stop of Tools in the log' 0 1 $w @('run', 'C:\w\a.cmd')
    [IO.File]::WriteAllText($env:FAKE_STOPS, ($stop -f 23) + "`r`n" + ($start -f 24) + "`r`n")
    Invoke-Case 'vmrun job: 13 when Tools stopped during the run' 13 5 $w @('job', $job) @{ FAKE_HANG = 'runProgramInGuest' }
    Invoke-Case 'vmrun reboot: 0 when VMware reset the guest hard' 0 0 $w @('reboot') @{ FAKE_STATE = 'hard' }
    Test-HardReset 'vmrun reboot: says that it was not graceful' $true
    Invoke-Case 'vmrun reboot: 0 with an old hard reset in the log' 0 0 $w @('reboot')
    Test-HardReset 'vmrun reboot: an old hard reset is not reported again' $false
    Remove-Item -LiteralPath $env:FAKE_TOOLSLOG
    Write-Config 'vmware' (Join-Path $dir 'typo.vmx')
    Invoke-Case 'vmrun status: 1, not 10, when the .vmx does not exist' 1 0 $w @('status') @{ FAKE_STATE = 'off' }
    Write-Config 'vmware' $env:FAKE_VMX
    # directoryExistsInGuest, script, launcher, marker in place of an old log, run, log
    Invoke-Case 'vmrun job: an old guest log is replaced before the launcher runs' 9 6 $w @('job', $job)

    [IO.File]::WriteAllText($env:FAKE_JOBLOG, '')
    Invoke-Case 'vmrun job: 1 for an empty log' 1 -1 $w @('job', $job)

    if ($isWin) {
        Write-Config 'vmware' ($dir.Replace('\', '/') + '/sub/../x.vmx')
        Invoke-Case 'vmrun status: a running VM whose path is written differently' 0 1 $w @('status') @{ FAKE_TOOLS = 'running' }
        $bad = Join-Path $dir 'bad.exe'; [IO.File]::WriteAllText($bad, 'not a program')
        $env:VMRUN = $bad
        Invoke-Case 'vmrun status: 1 when vmrun cannot be started' 1 0 $w @('status')
        Invoke-Case 'vmrun reboot: 1 when vmrun cannot be started' 1 0 $w @('reboot')
        $env:VBOXMANAGE = $bad
        Write-Config 'virtualbox' 'v'
        $w = Join-Path $PSScriptRoot '../backends/virtualbox/vbox-guest.ps1'
        Invoke-Case 'vbox status: 1 when VBoxManage cannot be started' 1 0 $w @('status')
    }
} finally {
    foreach ($v in $vars) { [Environment]::SetEnvironmentVariable($v, $old[$v]) }
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
