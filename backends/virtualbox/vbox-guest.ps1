<#
.SYNOPSIS
    vm-agent-bridge backend for Oracle VirtualBox (VBoxManage guestcontrol), PowerShell host.

.DESCRIPTION
    Same verbs as the VMware wrapper: status, push, pull, run, reboot, job, raw.
    Requires Guest Additions running in the guest.

    Credential handling: VBoxManage accepts --passwordfile. The wrapper writes the password to a
    temporary file inside your locked-down credential directory for the duration of one call and
    deletes it afterwards, so the password never appears on a command line.

    VirtualBox copyto/copyfrom keep the source file name, so push/pull destinations must end with
    the same file name as the source (or be a directory).

.NOTES
    Status: reference implementation written against the VBoxManage 7.x manual; not yet verified end to end.
#>
[CmdletBinding()]
param(
    # Checked below and not here: the errors of Mandatory and ValidateSet are translated by Windows.
    [Parameter(Position = 0)]
    [string]$Command,
    [string]$Profile = 'user',
    [switch]$NoWait,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Rest
)

$ErrorActionPreference = 'Stop'
# One English line for an error that nothing else handles, and exit code 1. PowerShell's own report
# of it is translated by Windows.
trap { Write-Error "$($_.Exception.Message)" -ErrorAction Continue; exit 1 }
. (Join-Path $PSScriptRoot '..\..\lib\common.ps1')
Assert-VabChoice 'command' $Command @('status', 'push', 'pull', 'run', 'reboot', 'job', 'raw')
if ($null -eq $Rest) { $Rest = @() }

function Find-VBoxManage {
    if ($env:VBOXMANAGE -and (Test-Path -LiteralPath $env:VBOXMANAGE)) { return $env:VBOXMANAGE }
    $cmd = Get-Command VBoxManage -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($root in @($env:VBOX_MSI_INSTALL_PATH, $env:VBOX_INSTALL_PATH, 'C:\Program Files\Oracle\VirtualBox')) {
        if ($root) { $p = Join-Path $root 'VBoxManage.exe'; if (Test-Path -LiteralPath $p) { return $p } }
    }
    throw 'VBoxManage not found. Set $env:VBOXMANAGE to its full path.'
}

$cfg = Get-VabConfig
if ($cfg.backend -ne 'virtualbox') { Write-Warning "config.json says backend '$($cfg.backend)' but you are calling the virtualbox wrapper" }
$vm = $cfg.vm
$vbox = Find-VBoxManage

# "finally" does not run when the process is killed (Task Manager, taskkill /F, power loss), and the
# password file then stays. Remove such files after an hour; a running call needs its file only for
# a moment. A failure here must not stop the verb.
Get-ChildItem -LiteralPath $cfg.credDir -Filter '.tmp-*.passwordfile' -File -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
    Remove-Item -Force -ErrorAction SilentlyContinue

# Windows PowerShell 5.1 turns redirected stderr of a program into error records, and with 'Stop'
# the first one ends the script before the exit code is read. So both callers use 'Continue'.
function Invoke-VBoxPlain([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    # catch/throw: a VBoxManage that cannot be started must still stop the script.
    try { $out = & $vbox @Arguments 2>&1 } catch { throw }
    $script:rc = $LASTEXITCODE
    return @($out | ConvertTo-VabLine)
}

function Invoke-VBoxGuest([string]$Sub, [string[]]$Arguments, [int]$TimeoutSec = 0) {
    # guestcontrol <vm> <sub> --username u --passwordfile <tmp> <args>
    $cred = Get-VabCredential $cfg $Profile
    $tmp = Join-Path $cfg.credDir (".tmp-{0}-{1}.passwordfile" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        [IO.File]::WriteAllText($tmp, $cred.GetNetworkCredential().Password, (New-Object System.Text.UTF8Encoding($false)))
        $vbArgs = @('guestcontrol', $vm, $Sub, '--username', $cred.UserName, '--passwordfile', $tmp) + $Arguments
        if ($TimeoutSec -gt 0) {
            $r = Invoke-VabTimed $vbox $vbArgs $TimeoutSec
            $script:rc = $r.Code; $out = $r.Lines
            # An ended VBoxManage leaves its guest session open, and a VM takes only 32 of them: after
            # some status calls during a slow start every guest call failed (seen on 7.2.24). Each
            # session name starts with the process id. No login; whatever this returns does not matter.
            if ($r.TimedOut) { [void](Invoke-VabTimed $vbox @('guestcontrol', $vm, 'closesession', '--session-name', "[$($r.Id)] VBoxManage*") 10) }
        } else {
            $ErrorActionPreference = 'Continue'   # only now: a failure above must still stop the script
            try { $out = & $vbox @vbArgs 2>&1 } catch { throw }
            $script:rc = $LASTEXITCODE
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
    $out = @($out | ConvertTo-VabLine)
    if ($script:rc -ne 0 -and ($out -join ' ') -match 'Maximum number of concurrent guest sessions') {
        # Waiting does not help, so this is not 13. Not closed here: one of them may still run a program.
        $out += "All guest sessions of this VM are in use. To close them, which ends the programs they still run: VBoxManage guestcontrol `"$vm`" closesession --all (again while it reports an error)"
    }
    return $out
}

# VirtualBox's texts for a login that the guest refused (GuestSessionImpl.cpp; the first one seen on 7.2.24).
$loginRefused = 'not able to logon|used to logon|VERR_AUTHENTICATION|VERR_ACCOUNT|VERR_PASSWORD'
# Its texts for a guest that does not answer yet. Same as in vbox-guest.sh. The last two were seen on
# 7.2.24 while the guest shuts down or starts; -1073741502 is 0xC0000142.
$notReady = 'execution service is not (ready|available)|Guest Additions are not installed or not ready|did not respond within time|Error starting guest session \(current status is|Waiting for guest process failed: (-1073741502|VERR_DUPLICATE)'

function Fail([string]$What, [string[]]$Output) {
    $text = ($Output -join "`n").Trim()
    # Without "Continue" Write-Error ends the script with 1 and the code below is never used.
    Write-Error "$What failed (VBoxManage exit $script:rc)$(if ($text) { ": $text" })" -ErrorAction Continue
    $code = 1
    if ($script:rc) { $code = $script:rc }
    if ($text -match $loginRefused) { $code = 11 } elseif ($text -match $notReady) { $code = 13 }
    exit $code
}

function ConvertFrom-VBoxRunCode([int]$Code) {
    # "guestcontrol run" returns the guest's exit code plus 32, and 126 for every code above 93.
    if ($Code -eq 126) { Write-Warning 'The guest exit code is above 93; VBoxManage does not tell which one. "job" does.' }
    if ($Code -gt 32 -and $Code -lt 126) { return $Code - 32 }
    return $Code
}

function Get-VmInfo {
    # showvminfo locks the VM for a moment, so calls at the same time make each other fail, with
    # several texts and even after half of the output (seen on 7.2.24). That passes: try again,
    # except for the two errors that do not. The pause is random, or the calls would meet again.
    foreach ($try in 1..6) {
        # A VM process that hangs keeps even showvminfo waiting without an end (seen on 7.2.24).
        $r = Invoke-VabTimed $vbox @('showvminfo', $vm, '--machinereadable') 30
        $script:rc = $r.Code; $info = @($r.Lines | ConvertTo-VabLine)
        if ($r.TimedOut -or $script:rc -eq 0 -or ($info -join ' ') -match 'Could not find a registered machine|only the process started by LaunchVMProcess') { break }
        if ($try -lt 6) { Start-Sleep -Milliseconds (Get-Random -Maximum 1900) }
    }
    return $info
}

function Get-VmBusyReason([string[]]$Info) {
    # While startvm prepares the VM, showvminfo itself is refused with the first text (seen on 7.2.24).
    if ($script:rc -eq 0) { return '' }
    $text = $Info -join ' '
    if ($text -match 'only the process started by LaunchVMProcess') { return 'the VM is starting' }
    if ($text -match '^no answer within') { return 'VBoxManage showvminfo did not answer within 30 s; the process of the VM may hang' }
    if ($text -match 'lock request pending|The object is not ready|The session is not locked|Failed to assign the machine') { return 'another VBoxManage call is using the VM' }
    return ''
}

function Get-VmState {
    $info = Get-VmInfo
    $why = Get-VmBusyReason $info
    if ($why) { Write-Error "VM '$vm' is not ready: $why" -ErrorAction Continue; exit 13 }
    if ($script:rc -ne 0) { Fail "showvminfo $vm" $info }
    return "$(($info | Where-Object { $_ -like 'VMState=*' }) -replace '^VMState=', '' -replace '"', '')"
}

function Assert-VmRunning { $s = Get-VmState; if ($s -ne 'running') { Exit-VabNotRunning $vm $s } }

function New-GuestDir([string]$Dir) {
    # The first login of push and job. Its failure is ignored (the directory may exist), except a
    # refused login: every further call would be one more failed login and could lock the account.
    $out = Invoke-VBoxGuest 'mkdir' @('--parents', $Dir)
    if ($script:rc -ne 0 -and ($out -join ' ') -match $loginRefused) {
        Write-Error "The guest refused the login of profile '$Profile'; stopped after one attempt: $(($out -join ' ').Trim())" -ErrorAction Continue
        exit 11
    }
    if ($script:rc -ne 0 -and ($out -join ' ') -match $notReady) {
        Write-Error "The guest is not ready: $(($out -join ' ').Trim())" -ErrorAction Continue
        exit 13
    }
}

function Get-RunArgs([string]$GuestScript) {
    if ($cfg.guestOS -eq 'windows') {
        # cmd.exe does not run a .ps1: it asks Windows to open it, and the call never ends.
        if ($GuestScript -match '\.ps1$') { return @('--', 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $GuestScript) }
        return @('--', 'C:\Windows\System32\cmd.exe', '/c', $GuestScript)
    }
    return @('--', '/bin/sh', $GuestScript)
}

function Resolve-CopyDest([string]$Source, [string]$Dest, [string]$Sep, [bool]$IsDir) {
    # The full file name to copy to. VBoxManage 7.2 takes its destination as a file name and refuses
    # an existing folder, so the wrapper never passes a folder. A folder is: an existing one
    # ($IsDir), a name that ends with a separator, or a last part without an extension that is not
    # the name of the source. Everything else is a file name.
    $leaf = ($Source -split '[\\/]')[-1]
    $last = ($Dest -split '[\\/]')[-1]
    if ($IsDir -or $last -eq '' -or ($last -ne $leaf -and -not [IO.Path]::HasExtension($last))) {
        return $Dest.TrimEnd('\', '/') + $Sep + $leaf
    }
    return $Dest
}

function Get-ParentDir([string]$Path, [string]$Sep) {
    $dir = ($Path -replace '[^\\/]+$', '').TrimEnd('\', '/')
    if ($dir -eq '' -or $dir -match '^[A-Za-z]:$') { $dir += $Sep }
    return $dir
}

function Copy-ToGuest([string]$Source, [string]$GuestFile) {
    $out = Invoke-VBoxGuest 'copyto' @('--target-directory', $GuestFile, $Source)
    if ($script:rc -ne 0) { Fail "push $Source -> $GuestFile" $out }
}

switch ($Command) {

    'status' {
        $info = Get-VmInfo
        $why = Get-VmBusyReason $info
        if ($why) {
            Write-Host ("VM        : {0}" -f $vm)
            Write-Host ("Auth ({0}) : UNREACHABLE - {1}" -f $Profile, $why); exit 13
        }
        if ($script:rc -ne 0) { Fail "showvminfo $vm" $info }
        $state = ($info | Where-Object { $_ -like 'VMState=*' }) -replace '^VMState=', '' -replace '"', ''
        # In quotes: VBoxManage leaves the line out for a VM that is off, and -f fails on an empty list.
        $ga = "$(($info | Where-Object { $_ -like 'GuestAdditionsRunLevel=*' }) -replace '^GuestAdditionsRunLevel=', '')"
        Write-Host ("VM        : {0}" -f $vm)
        Write-Host ("Power     : {0}" -f $state)
        Write-Host ("Additions : run level {0} (2 = userland ready, 3 = desktop)" -f $ga)
        # Starting up is not off: 13 tells a polling caller to wait, 10 to start the VM.
        if ($state -in 'starting', 'restoring') { Write-Host ("Auth ({0}) : UNREACHABLE - the VM is {1}" -f $Profile, $state); exit 13 }
        # Between the start and "starting", 7.2.24 says "poweroff" for up to 30 s, with a SessionName.
        $session = "$(($info | Where-Object { $_ -like 'SessionName=*' }) -replace '^SessionName=', '' -replace '"', '')"
        if ($state -in 'poweroff', 'saved', 'aborted' -and $session) { Write-Host ("Auth ({0}) : UNREACHABLE - the VM is starting, or open in VirtualBox ({1})" -f $Profile, $session); exit 13 }
        if ($state -ne 'running') { exit 10 }
        $who = if ($cfg.guestOS -eq 'windows') { @('--wait-stdout', '--', 'C:\Windows\System32\whoami.exe') } else { @('--wait-stdout', '--', '/usr/bin/id', '-un') }
        $limit = Get-VabStatusTimeout
        $out = Invoke-VBoxGuest 'run' $who $limit
        # 13: the Guest Additions are not ready or do not answer.
        if ($script:rc -ne 0 -and ($out -join ' ') -match "^no answer within|$notReady") {
            Write-Host ("Auth ({0}) : UNREACHABLE - {1}" -f $Profile, (($out -join ' ').Trim())); exit 13
        }
        # No text at all: seen once while Windows was starting.
        if ($script:rc -eq 1 -and ($out -join '').Trim() -eq '') { Write-Host ("Auth ({0}) : UNREACHABLE - VBoxManage ended with 1 and gave no reason" -f $Profile); exit 13 }
        # 11 tells the caller not to try again, so only a refused login gives it.
        if ($script:rc -ne 0 -and ($out -join ' ') -match $loginRefused) { Write-Host ("Auth ({0}) : FAILED - {1}" -f $Profile, (($out -join ' ').Trim())); exit 11 }
        if ($script:rc -ne 0) { Write-Host ("Auth ({0}) : UNKNOWN - VBoxManage exit {1}: {2}" -f $Profile, $script:rc, (($out -join ' ').Trim())); exit 1 }
        Write-Host ("Auth ({0}) : OK ({1})" -f $Profile, (($out -join ' ').Trim()))
        if ($cfg.guestOS -eq 'windows') {
            # One more guest call, after the login has worked. Whatever it returns, status stays 0.
            $out = Invoke-VBoxGuest 'run' @('--wait-stdout', '--', 'C:\Windows\System32\tasklist.exe', '/fo', 'csv', '/nh', '/fi', 'IMAGENAME eq explorer.exe') $limit
            if ($script:rc -eq 0) { Write-Host ("Session   : {0}" -f (Get-VabSessionFromTasklist $out)) }
            else { Write-Host ("Session   : unknown (tasklist in the guest failed: {0})" -f (($out -join ' ').Trim())) }
        }
        exit 0
    }

    'push' {
        if ($Rest.Count -ne 2) { throw 'usage: push <hostPath> <guestPath>' }
        $hostPath = (Resolve-Path -LiteralPath $Rest[0]).Path
        $sep = if ($cfg.guestOS -eq 'windows') { '\' } else { '/' }
        $dest = Resolve-CopyDest $hostPath $Rest[1] $sep $false
        Assert-VmRunning
        New-GuestDir (Get-ParentDir $dest $sep)
        $out = Invoke-VBoxGuest 'copyto' @('--target-directory', $dest, $hostPath)
        if ($script:rc -ne 0 -and ($out -join ' ') -match 'already exists and is a directory') {
            $dest = Resolve-CopyDest $hostPath $dest $sep $true   # a folder such as C:\my.dir
            $out = Invoke-VBoxGuest 'copyto' @('--target-directory', $dest, $hostPath)
        }
        if ($script:rc -ne 0) { Fail "push $hostPath -> $dest" $out }
        Write-Host "pushed $hostPath -> $dest"
        exit 0
    }

    'pull' {
        if ($Rest.Count -ne 2) { throw 'usage: pull <guestPath> <hostPath>' }
        $hostDest = Resolve-VabHostPath $Rest[1]
        $dest = Resolve-CopyDest $Rest[0] $hostDest ([string][IO.Path]::DirectorySeparatorChar) (Test-Path -LiteralPath $hostDest -PathType Container)
        $dir = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Assert-VmRunning
        $out = Invoke-VBoxGuest 'copyfrom' @('--target-directory', $dest, $Rest[0])
        if ($script:rc -ne 0) { Fail "pull $($Rest[0]) -> $dest" $out }
        Write-Host "pulled $($Rest[0]) -> $dest"
        exit 0
    }

    'run' {
        if ($Rest.Count -ne 1) { throw 'usage: run <guestScriptPath> [-NoWait]' }
        $runArgs = Get-RunArgs $Rest[0]
        Assert-VmRunning
        # Only "start" returns at once; "run" waits for the end of the program even without --wait-*.
        if ($NoWait) { $out = Invoke-VBoxGuest 'start' $runArgs }
        else { $out = Invoke-VBoxGuest 'run' (@('--wait-stdout', '--wait-stderr') + $runArgs) }
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        # 1 is VBoxManage's own error: a guest code of 1 arrives as 33.
        if ($script:rc -eq 1 -and ($out -join ' ') -match $loginRefused) { exit 11 }
        if ($script:rc -eq 1 -and ($out -join ' ') -match $notReady) { exit 13 }
        exit (ConvertFrom-VBoxRunCode $script:rc)
    }

    'reboot' {
        Assert-VmRunning
        # Through the Guest Additions, without a login, and the guest shuts down cleanly. Not every
        # version has it; then a program in the guest does it, with the rights of the profile.
        $plain = Invoke-VBoxPlain @('controlvm', $vm, 'reboot')
        if ($script:rc -eq 0) { Write-Host 'reboot requested. Poll "status": it exits 13 while the guest is down, then 0 again.'; exit 0 }
        # 5 s: "run" still has to report the exit code of shutdown.exe.
        $rebootArgs = if ($cfg.guestOS -eq 'windows') { @('--', 'C:\Windows\System32\shutdown.exe', '/r', '/t', '5') } else { @('--', '/bin/sh', '-c', 'systemctl reboot || reboot') }
        $out = Invoke-VBoxGuest 'run' $rebootArgs
        if ($script:rc -ne 0) {
            if ($script:rc -gt 32) { $script:rc = 1 }   # the code of the guest program means nothing here
            Fail 'reboot' (@($plain) + $out)
        }
        Write-Host 'reboot requested. Poll "status": it exits 13 while the guest is down, then 0 again.'
        exit 0
    }

    'job' {
        if ($Rest.Count -ne 1) { throw 'usage: job <hostScript> [-Profile p]' }
        $hostScript = (Resolve-Path -LiteralPath $Rest[0]).Path
        $leaf = [IO.Path]::GetFileName($hostScript)
        Assert-VabJobScriptName $leaf
        if ($leaf -match '\s') { throw "Script file name must not contain spaces ('$leaf')" }
        $base = [IO.Path]::GetFileNameWithoutExtension($hostScript)
        $jobDir = Get-VabJobDir
        $guestScript = Get-VabGuestPath $cfg $leaf
        $guestLauncher = Get-VabGuestPath $cfg ($base + (Get-VabLauncherExtension $cfg))
        $guestLog = Get-VabGuestPath $cfg "$base.log"
        $hostLauncher = Join-Path $jobDir ($base + (Get-VabLauncherExtension $cfg))
        $hostLog = Join-Path $jobDir "$base.log"

        Write-VabTextFile $hostLauncher (New-VabLauncherText $cfg $guestScript $guestLog) -Unix:($cfg.guestOS -ne 'windows')
        Assert-VmRunning
        New-GuestDir $cfg.guestWorkDir
        Write-VabJobMarker $hostLog
        Copy-ToGuest $hostScript $guestScript
        Copy-ToGuest $hostLauncher $guestLauncher
        Copy-ToGuest $hostLog $guestLog
        $out = Invoke-VBoxGuest 'run' (@('--wait-stdout', '--wait-stderr') + (Get-RunArgs $guestLauncher))
        $noResult = if ($script:rc -eq 1 -and ($out -join ' ') -match $notReady) { 13 } else { 1 }
        if ($script:rc -ne 0) { Write-Warning "The launcher call returned $($script:rc): $(($out -join ' ').Trim())" }
        if (Test-Path -LiteralPath $hostLog) { Remove-Item -LiteralPath $hostLog -Force }
        $out = Invoke-VBoxGuest 'copyfrom' @('--target-directory', $hostLog, $guestLog)
        if ($script:rc -ne 0) { Fail "pull $guestLog" $out }
        Complete-VabJob $leaf $guestLog $hostLog $noResult
    }

    'raw' {
        if ($Rest.Count -lt 1) { throw 'usage: raw <guestcontrol-subcommand> [args...]' }
        $out = Invoke-VBoxGuest $Rest[0] $(if ($Rest.Count -gt 1) { $Rest[1..($Rest.Count - 1)] } else { @() })
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        exit $script:rc
    }
}
