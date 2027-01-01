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
    return @($out | ForEach-Object { "$_" })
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
        } else {
            $ErrorActionPreference = 'Continue'   # only now: a failure above must still stop the script
            try { $out = & $vbox @vbArgs 2>&1 } catch { throw }
            $script:rc = $LASTEXITCODE
        }
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
    return @($out | ForEach-Object { "$_" })
}

function Fail([string]$What, [string[]]$Output) {
    $text = ($Output -join "`n").Trim()
    # Without "Continue" Write-Error ends the script with 1 and the code below is never used.
    Write-Error "$What failed (VBoxManage exit $script:rc)$(if ($text) { ": $text" })" -ErrorAction Continue
    $code = 1
    if ($script:rc) { $code = $script:rc }
    exit $code
}

function ConvertFrom-VBoxRunCode([int]$Code) {
    # "guestcontrol run" returns the guest's exit code plus 32, and 126 for every code above 93.
    if ($Code -eq 126) { Write-Warning 'The guest exit code is above 93; VBoxManage does not tell which one. "job" does.' }
    if ($Code -gt 32 -and $Code -lt 126) { return $Code - 32 }
    return $Code
}

function Get-VmState {
    $info = Invoke-VBoxPlain @('showvminfo', $vm, '--machinereadable')
    if ($script:rc -ne 0) { Fail "showvminfo $vm" $info }
    return "$(($info | Where-Object { $_ -like 'VMState=*' }) -replace '^VMState=', '' -replace '"', '')"
}

function Assert-VmRunning { $s = Get-VmState; if ($s -ne 'running') { Exit-VabNotRunning $vm $s } }

function New-GuestDir([string]$Dir) {
    # The first login of push and job. Its failure is ignored (the directory may exist), except a
    # refused login: every further call would be one more failed login and could lock the account.
    $out = Invoke-VBoxGuest 'mkdir' @('--parents', $Dir)
    if ($script:rc -ne 0 -and ($out -join ' ') -match 'not able to logon|used to logon|VERR_AUTHENTICATION|VERR_ACCOUNT|VERR_PASSWORD') {
        Write-Error "The guest refused the login of profile '$Profile'; stopped after one attempt: $(($out -join ' ').Trim())" -ErrorAction Continue
        exit 11
    }
}

function Get-RunArgs([string]$GuestScript) {
    if ($cfg.guestOS -eq 'windows') { return @('--exe', 'C:\Windows\System32\cmd.exe', '--', 'cmd.exe', '/c', $GuestScript) }
    return @('--exe', '/bin/sh', '--', 'sh', $GuestScript)
}

function Split-Dest([string]$Source, [string]$Dest) {
    # VBoxManage keeps the file name; return the directory part of $Dest, validating the leaf.
    $srcLeaf = [IO.Path]::GetFileName($Source)
    $destLeaf = if ($cfg.guestOS -eq 'windows') { $Dest.Split('\')[-1] } else { $Dest.Split('/')[-1] }
    if ($destLeaf -eq $srcLeaf) {
        $dir = $Dest.Substring(0, $Dest.Length - $destLeaf.Length).TrimEnd('\', '/')
        return $dir
    }
    if (-not [IO.Path]::HasExtension($destLeaf)) { return $Dest }  # treat as directory
    throw "VirtualBox copies keep the file name; destination must end with '$srcLeaf' or be a directory (got '$Dest')"
}

switch ($Command) {

    'status' {
        $info = Invoke-VBoxPlain @('showvminfo', $vm, '--machinereadable')
        # While startvm prepares the VM, showvminfo itself is refused with this text (seen on 7.2.24).
        if ($script:rc -ne 0 -and ($info -join ' ') -match 'only the process started by LaunchVMProcess') {
            Write-Host ("VM        : {0}" -f $vm)
            Write-Host ("Auth ({0}) : UNREACHABLE - the VM is starting" -f $Profile); exit 13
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
        if ($state -ne 'running') { exit 10 }
        $who = if ($cfg.guestOS -eq 'windows') { @('--exe', 'C:\Windows\System32\whoami.exe', '--wait-stdout', '--', 'whoami') } else { @('--exe', '/usr/bin/id', '--wait-stdout', '--', 'id', '-un') }
        $limit = Get-VabStatusTimeout
        $out = Invoke-VBoxGuest 'run' $who $limit
        # 13: the Guest Additions are not ready or do not answer. Same texts as in vbox-guest.sh.
        if ($script:rc -ne 0 -and ($out -join ' ') -match '^no answer within|execution service is not (ready|available)|Guest Additions are not installed or not ready|did not respond within time') {
            Write-Host ("Auth ({0}) : UNREACHABLE - {1}" -f $Profile, (($out -join ' ').Trim())); exit 13
        }
        if ($script:rc -ne 0) { Write-Host ("Auth ({0}) : FAILED - {1}" -f $Profile, (($out -join ' ').Trim())); exit 11 }
        Write-Host ("Auth ({0}) : OK ({1})" -f $Profile, (($out -join ' ').Trim()))
        if ($cfg.guestOS -eq 'windows') {
            # One more guest call, after the login has worked. Whatever it returns, status stays 0.
            $out = Invoke-VBoxGuest 'run' @('--exe', 'C:\Windows\System32\tasklist.exe', '--wait-stdout', '--', 'tasklist', '/fo', 'csv', '/nh', '/fi', 'IMAGENAME eq explorer.exe') $limit
            if ($script:rc -eq 0) { Write-Host ("Session   : {0}" -f (Get-VabSessionFromTasklist $out)) }
            else { Write-Host ("Session   : unknown (tasklist in the guest failed: {0})" -f (($out -join ' ').Trim())) }
        }
        exit 0
    }

    'push' {
        if ($Rest.Count -ne 2) { throw 'usage: push <hostPath> <guestPath>' }
        $hostPath = (Resolve-Path -LiteralPath $Rest[0]).Path
        $dir = Split-Dest $hostPath $Rest[1]
        Assert-VmRunning
        New-GuestDir $dir
        $out = Invoke-VBoxGuest 'copyto' @('--target-directory', $dir, $hostPath)
        if ($script:rc -ne 0) { Fail "push $hostPath -> $dir" $out }
        Write-Host "pushed $hostPath -> $dir"
        exit 0
    }

    'pull' {
        if ($Rest.Count -ne 2) { throw 'usage: pull <guestPath> <hostPath>' }
        $hostDest = [IO.Path]::GetFullPath($Rest[1])
        $dir = if ([IO.Path]::GetFileName($hostDest) -eq (($Rest[0] -split '[\\/]')[-1])) { Split-Path -Parent $hostDest } else { $hostDest }
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Assert-VmRunning
        $out = Invoke-VBoxGuest 'copyfrom' @('--target-directory', $dir, $Rest[0])
        if ($script:rc -ne 0) { Fail "pull $($Rest[0]) -> $dir" $out }
        Write-Host "pulled $($Rest[0]) -> $dir"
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
        exit (ConvertFrom-VBoxRunCode $script:rc)
    }

    'reboot' {
        # 5 s: "run" still has to report the exit code of shutdown.exe.
        $rebootArgs = if ($cfg.guestOS -eq 'windows') { @('--exe', 'C:\Windows\System32\shutdown.exe', '--', 'shutdown', '/r', '/t', '5') } else { @('--exe', '/bin/sh', '--', 'sh', '-c', 'systemctl reboot || reboot') }
        Assert-VmRunning
        $out = Invoke-VBoxGuest 'run' $rebootArgs
        if ($script:rc -ne 0) { Fail 'reboot' $out }
        Write-Host 'reboot requested. Poll "status" until Additions run level is back to 2 or 3.'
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
        $out = Invoke-VBoxGuest 'copyto' @('--target-directory', $cfg.guestWorkDir, $hostScript, $hostLauncher, $hostLog)
        if ($script:rc -ne 0) { Fail 'push job files' $out }
        $out = Invoke-VBoxGuest 'run' (@('--wait-stdout', '--wait-stderr') + (Get-RunArgs $guestLauncher))
        if ($script:rc -ne 0) { Write-Warning "The launcher call returned $($script:rc): $(($out -join ' ').Trim())" }
        if (Test-Path -LiteralPath $hostLog) { Remove-Item -LiteralPath $hostLog -Force }
        $out = Invoke-VBoxGuest 'copyfrom' @('--target-directory', $jobDir, $guestLog)
        if ($script:rc -ne 0) { Fail "pull $guestLog" $out }
        Complete-VabJob $leaf $guestLog $hostLog
    }

    'raw' {
        if ($Rest.Count -lt 1) { throw 'usage: raw <guestcontrol-subcommand> [args...]' }
        $out = Invoke-VBoxGuest $Rest[0] $(if ($Rest.Count -gt 1) { $Rest[1..($Rest.Count - 1)] } else { @() })
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        exit $script:rc
    }
}
