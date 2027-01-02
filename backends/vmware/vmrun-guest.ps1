<#
.SYNOPSIS
    vm-agent-bridge backend for VMware Workstation / Fusion / Player (vmrun), PowerShell host.

.DESCRIPTION
    Verbs:
      status  [-Profile p]              VM running? tools running? credential authenticates?
                                        Windows guest: a "Session" line tells whether somebody is
                                        logged on to the desktop (information only)
                                        exit 0 ok, 10 VM not running, 11 auth failed,
                                        13 guest agent not running / not answering (bounded by
                                        VM_AGENT_BRIDGE_STATUS_TIMEOUT seconds, default 45)
      push    <hostPath> <guestPath>    copy a file into the guest
      pull    <guestPath> <hostPath>    copy a file out of the guest
      run     <guestScript> [-NoWait]   run a .cmd/.bat/.ps1 (Windows guest) or .sh (Linux guest) already in the guest
      reboot                            graceful restart through VMware Tools (no credential needed)
      job     <hostScript> [-Profile p] push + launcher + run + pull log + print log; exit code = script's RC
      raw     <vmrunCommand> [args...]  pass-through; credential and vmx path are injected after the command

    The guest password is read from the DPAPI file named in config.json and handed to vmrun on its
    command line (that is the only interface vmrun has). It is never printed.

.NOTES
    Verified on: Windows 11 host, VMware Workstation 17/26, Windows 11 guest, non-admin and admin guest accounts.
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
trap {
    Write-Error "$($_.Exception.Message)" -ErrorAction Continue
    if ($env:VAB_RELAY) { Send-VabRelay "$($_.Exception.Message)" }
    exit 1
}
. (Join-Path $PSScriptRoot '..\..\lib\common.ps1')
Assert-VabChoice 'command' $Command @('status', 'push', 'pull', 'run', 'reboot', 'job', 'raw')
if ($null -eq $Rest) { $Rest = @() }

function Find-Vmrun {
    if ($env:VMRUN -and (Test-Path -LiteralPath $env:VMRUN)) { return $env:VMRUN }
    $cmd = Get-Command vmrun -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        'C:\Program Files\VMware\VMware Workstation\vmrun.exe',
        'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe',
        'C:\Program Files (x86)\VMware\VMware Player\vmrun.exe',
        '/Applications/VMware Fusion.app/Contents/Public/vmrun',
        '/usr/bin/vmrun'
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    throw 'vmrun not found. Set $env:VMRUN to its full path.'
}

$cfg = Get-VabConfig
if ($cfg.backend -ne 'vmware') { Write-Warning "config.json says backend '$($cfg.backend)' but you are calling the vmware wrapper" }
$vmx = $cfg.vm
$vmrun = Find-Vmrun
# $IsMacOS only exists on PowerShell 6+; Windows PowerShell 5.1 runs under Set-StrictMode here.
$hostType = if ((Get-Variable -Name IsMacOS -ErrorAction SilentlyContinue) -and $IsMacOS) { 'fusion' } else { 'ws' }
$vmEncryptionCred = Get-VabVmEncryptionCredential $cfg

$script:rc = 0
$script:timedOut = $false

# When VMware Tools stop while a guest program runs, vmrun never learns that the program ended, even
# after Tools are back (seen on 26.5; other guest calls end by themselves with "Tools are not
# running"). checkToolsState keeps saying "running", but the host's vmware.log shows the stop.
function Read-VmwareLog([long]$Tail) {
    # The last $Tail bytes of vmware.log next to the .vmx (0 = all of it), or '' without a log.
    try {
        $log = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($vmx))) 'vmware.log'
        $s = New-Object IO.FileStream($log, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try {
            if ($Tail -and $s.Length -gt $Tail) { [void]$s.Seek(-$Tail, [IO.SeekOrigin]::End) }
            return (New-Object IO.StreamReader($s, [Text.Encoding]::UTF8)).ReadToEnd()
        } finally { $s.Dispose() }
    } catch { return '' }
}
function Get-ToolsStopLine {
    # The last such line, or nothing (no log, or another version that writes other lines).
    return [string]((Read-VmwareLog 1MB) -split "`r?`n" -match 'TOOLS: appName=toolbox, oldStatus=\d+, status=0,' | Select-Object -Last 1)
}
$script:stopLine = ''; $script:stopClock = $null
function Test-ToolsStopped {
    # The reason to end a runProgramInGuest, or nothing. Waits 10 s: the program may end just then.
    if (-not $script:stopClock) {
        $line = Get-ToolsStopLine
        if ($line -and $line -cne $script:stopLine) { $script:stopClock = [Diagnostics.Stopwatch]::StartNew() }
    } elseif ($script:stopClock.Elapsed.TotalSeconds -ge 10) {
        'VMware Tools stopped or restarted while the guest program was running, and vmrun does not return after that. The program may still run, or may have ended; look at its output in the guest before you start it again.'
    }
}

function Invoke-VmrunProcess([string[]]$Arguments, [string]$GuestUser, [string]$GuestPassword, [int]$TimeoutSec = 0) {
    # Supports either or both credential types without printing their values. The optional
    # -vp secret unlocks the VMware image; -gu/-gp remains for use inside the guest.
    # TimeoutSec > 0 bounds the call; on expiry $script:timedOut is set and $script:rc is 124.
    $encryptionPw = $null
    $script:timedOut = $false
    try {
        if ($vmEncryptionCred) { $encryptionPw = $vmEncryptionCred.GetNetworkCredential().Password }
        $vmArgs = @('-T', $hostType)
        if ($encryptionPw) { $vmArgs += @('-vp', $encryptionPw) }
        if ($GuestUser) { $vmArgs += @('-gu', $GuestUser, '-gp', $GuestPassword) }
        $vmArgs += $Arguments
        $giveUp = $null
        if ($TimeoutSec -eq 0 -and $Arguments[0] -eq 'runProgramInGuest') {
            $giveUp = ${function:Test-ToolsStopped}; $script:stopLine = Get-ToolsStopLine; $script:stopClock = $null
        }
        $r = Invoke-VabTimed $vmrun $vmArgs $TimeoutSec $giveUp
        $script:rc = $r.Code; $script:timedOut = $r.TimedOut; $out = $r.Lines
    } finally {
        $encryptionPw = $null
        $vmArgs = $null
    }
    return @($out | ConvertTo-VabLine)
}

function Invoke-VmrunPlain([string[]]$Arguments, [int]$TimeoutSec = 0) {
    return @(Invoke-VmrunProcess $Arguments $null $null $TimeoutSec)
}

function Invoke-VmrunAuth([string[]]$Arguments, [int]$TimeoutSec = 0) {
    $cred = Get-VabCredential $cfg $Profile
    $pw = $cred.GetNetworkCredential().Password
    try {
        return @(Invoke-VmrunProcess $Arguments $cred.UserName $pw $TimeoutSec)
    } finally {
        $pw = $null
    }
}

# vmrun's texts for a refused guest login, then those for a wrong or missing image password.
$loginRefused = 'Invalid user name or password|Incorrect password|password is required|Authentication for encrypted virtual machine failed'

function Fail([string]$What, [string[]]$Output) {
    $text = ($Output -join "`n").Trim()
    # Without "Continue" Write-Error ends the script with 1 and the code below is never used.
    Write-Error "$What failed (vmrun exit $script:rc)$(if ($text) { ": $text" })" -ErrorAction Continue
    $code = 1
    if ($script:rc) { $code = $script:rc }
    if ($text -match $loginRefused) { $code = 11 }
    # Same as "status" and "job": the guest agent does not answer, so wait and ask again. vmrun has
    # two texts for it ("... in the virtual machine" and "... in the guest").
    elseif ($text -match 'Tools are not running|^VMware Tools stopped') { $code = 13 }
    exit $code
}

function Test-VmRunning {
    # vmrun prints full paths with backslashes; config.json may hold "C:/VMs/x.vmx" or "..\x.vmx".
    $want = $vmx
    try { $want = [IO.Path]::GetFullPath($vmx) } catch { }
    return @(Invoke-VmrunPlain @('list') | Where-Object { $_ -ieq $vmx -or $_ -ieq $want }).Count -gt 0
}

function Assert-VmxExists {
    # For a VM that is not running: a mistyped path must not look like a VM that is off.
    if (-not (Test-Path -LiteralPath $vmx)) { throw "The VM file '$vmx' does not exist. Check 'vm' in $($cfg._path)" }
}

function Assert-VmRunning { if (-not (Test-VmRunning)) { Assert-VmxExists;  Exit-VabNotRunning $vmx 'not in "vmrun list"' } }

function Ensure-GuestWorkDir {
    $out = Invoke-VmrunAuth @('directoryExistsInGuest', $vmx, $cfg.guestWorkDir)
    $text = ($out -join ' ').Trim()
    if ($text -match 'The directory exists') { return }
    if ($script:rc -ne 0 -and $text -notmatch 'not exist') {
        # Stop at the first refused login: every further call would be one more failed login and
        # could lock the guest account. Same codes as vmrun-guest.sh.
        if ($text -match $loginRefused) { $script:rc = 11 }
        elseif ($text -match 'Tools are not running') { $script:rc = 13 }
        Write-Error "The first guest call failed; the job was not started and no further login was tried: $text" -ErrorAction Continue
        exit $script:rc
    }
    $out = Invoke-VmrunAuth @('createDirectoryInGuest', $vmx, $cfg.guestWorkDir)
    if ($script:rc -ne 0 -and -not (($out -join ' ') -match 'already exists')) { Fail "createDirectoryInGuest $($cfg.guestWorkDir)" $out }
}

function Get-GuestInterpreterArgs([string]$GuestScript) {
    if ($cfg.guestOS -eq 'windows') {
        if ($GuestScript -match '\s') { throw "Guest script path must not contain spaces ('$GuestScript'); vmrun mangles quoted arguments." }
        # cmd.exe does not run a .ps1: it asks Windows to open it. Through cmd.exe and not directly:
        # vmrun puts quotes around each argument, and powershell.exe then takes them for one word.
        if ($GuestScript -match '\.ps1$') { $GuestScript = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $GuestScript" }
        return @('C:\Windows\System32\cmd.exe', "/c $GuestScript")
    }
    return @('/bin/sh', $GuestScript)
}

switch ($Command) {

    'status' {
        $isRunning = Test-VmRunning
        Write-Host ("VM        : {0}" -f $vmx)
        Write-Host ("Power     : {0}" -f $(if ($isRunning) { 'running' } else { 'not running' }))
        if (-not $isRunning) { Assert-VmxExists; exit 10 }
        $limit = Get-VabStatusTimeout
        $tools = Invoke-VmrunPlain @('checkToolsState', $vmx) $limit
        $toolsText = (($tools -join ' ').Trim())
        Write-Host ("Tools     : {0}" -f $toolsText)
        if ($script:timedOut) {
            # The VMX itself did not answer in time: overloaded host, not a guest state question.
            Write-Host ("Auth ({0}) : UNREACHABLE - checkToolsState did not answer within {1}s (host overloaded or short of memory?)" -f $Profile, $limit)
            exit 13
        }
        if ($script:rc -ne 0) {
            # checkToolsState failed outright - the VMX could not be opened (encryption credential,
            # permissions, stale VMX). That is an authentication/VM problem, not a stopped guest
            # agent, and must not be reported as 13.
            Write-Host ("Auth ({0}) : FAILED - cannot query the VM: {1}" -f $Profile, $toolsText)
            exit 11
        }
        # "installed" does not prove that the agent is down: after a resume vmrun kept printing it
        # while the guest already ran commands. The probe below has a time limit, so let it decide.
        if ($toolsText -notmatch '^(running|installed)') {
            # Without a running guest agent the authentication probe below cannot succeed and
            # blocks for minutes. Say so at once: "running" power state does not mean a booted OS.
            Write-Host ("Auth ({0}) : SKIPPED - guest agent not running (guest still booting, in recovery/BSOD, or halted in a kernel debugger)" -f $Profile)
            exit 13
        }
        $procs = Invoke-VmrunAuth @('listProcessesInGuest', $vmx) $limit
        if ($script:timedOut) {
            # Tools state can be stale ("running") while the guest is frozen, e.g. at a kernel
            # debugger break. A guest that is merely slow (paging host, heavy guest load) lands
            # here too, so raise VM_AGENT_BRIDGE_STATUS_TIMEOUT before believing the worst.
            Write-Host ("Auth ({0}) : UNREACHABLE - guest agent did not answer within {1}s (guest frozen, halted in a kernel debugger, or the host is starved of memory?)" -f $Profile, $limit)
            exit 13
        }
        if ($script:rc -ne 0) {
            $probeText = (($procs -join ' ').Trim())
            if ($probeText -match 'Tools are not running') {
                # vmrun gives up on its own (about a minute) with this message when the guest agent
                # does not answer the probe. Seen live with checkToolsState still "running": agent
                # stopped, guest rebooting, bugcheck screen, and also a healthy but slow guest whose
                # process listing outlasted vmrun's wait while "job" kept working. Not a credential
                # failure, so it must not be reported as 11.
                Write-Host ("Auth ({0}) : UNREACHABLE - {1} (guest agent down, guest rebooting or crashed, or too slow for the process-list probe; a working 'job' proves the guest is usable)" -f $Profile, $probeText)
                exit 13
            }
            # 11 tells the caller not to try again, so only a refused login gives it.
            if ($probeText -match "$loginRefused|Authentication failure") {
                Write-Host ("Auth ({0}) : FAILED - {1}" -f $Profile, $probeText)
                exit 11
            }
            Write-Host ("Auth ({0}) : UNKNOWN - vmrun exit {1}: {2}" -f $Profile, $script:rc, $probeText)
            exit 1
        }
        $count = ($procs | Select-Object -First 1)
        Write-Host ("Auth ({0}) : OK ({1})" -f $Profile, $count)
        # From the process list that the probe above already returned: no further guest call.
        if ($cfg.guestOS -eq 'windows') { Write-Host ("Session   : {0}" -f (Get-VabSessionFromProcessList $procs)) }
        exit 0
    }

    'push' {
        if ($Rest.Count -ne 2) { throw 'usage: push <hostPath> <guestPath>' }
        $hostPath = (Resolve-Path -LiteralPath $Rest[0]).Path
        Assert-VmRunning
        if ($hostPath.Length -gt 200) { Write-Warning 'Host path is very long; vmrun copies have been seen to fail on long paths.' }
        $dest = Join-VabCopyDest $hostPath $Rest[1] $(if ($cfg.guestOS -eq 'windows') { '\' } else { '/' }) $false
        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostPath, $dest)
        if ($script:rc -ne 0) { Fail "push $hostPath -> $dest" $out }
        Write-Host "pushed $hostPath -> $dest"
        exit 0
    }

    'pull' {
        if ($Rest.Count -ne 2) { throw 'usage: pull <guestPath> <hostPath>' }
        $hostPath = Resolve-VabHostPath $Rest[1]
        $hostPath = Join-VabCopyDest $Rest[0] $hostPath ([string][IO.Path]::DirectorySeparatorChar) (Test-Path -LiteralPath $hostPath -PathType Container)
        Assert-VmRunning
        $out = Invoke-VmrunAuth @('copyFileFromGuestToHost', $vmx, $Rest[0], $hostPath)
        if ($script:rc -ne 0) { Fail "pull $($Rest[0]) -> $hostPath" $out }
        Write-Host "pulled $($Rest[0]) -> $hostPath"
        exit 0
    }

    'run' {
        if ($Rest.Count -ne 1) { throw 'usage: run <guestScriptPath> [-NoWait]' }
        $interp = Get-GuestInterpreterArgs $Rest[0]
        Assert-VmRunning
        $vmArgs = @('runProgramInGuest', $vmx)
        if ($NoWait) { $vmArgs += '-noWait' }
        $vmArgs += $interp
        $out = Invoke-VmrunAuth $vmArgs
        if ($script:rc -ne 0) { Fail "run $($Rest[0])" $out }
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        exit 0
    }

    'reboot' {
        Assert-VmRunning
        # "reset soft" falls back to a hard reset when Tools cannot take the request, for example a few
        # seconds after a boot. vmrun then still returns 0 and prints nothing; only vmware.log says so.
        $before = [regex]::Matches((Read-VmwareLog 0), 'Trying hard reset').Count
        $out = Invoke-VmrunPlain @('reset', $vmx, 'soft')
        if ($script:rc -ne 0) { Fail 'reboot (reset soft)' $out }
        if ([regex]::Matches((Read-VmwareLog 0), 'Trying hard reset').Count -gt $before) {
            Write-Host 'reboot done. Poll "status" until it ends with 0.'
            [Console]::Error.WriteLine('WARN: NOT graceful: the guest did not take the request and VMware reset it hard (vmware.log: "Trying hard reset"). Unsaved work in the guest may be lost.')
        } else { Write-Host 'reboot requested (graceful, via VMware Tools). Poll "status" until it ends with 0.' }
        exit 0
    }

    'job' {
        if ($Rest.Count -ne 1) { throw 'usage: job <hostScript.ps1|.cmd|.bat|.sh> [-Profile p]' }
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
        Ensure-GuestWorkDir

        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostScript, $guestScript)
        if ($script:rc -ne 0) { Fail "push $hostScript" $out }
        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostLauncher, $guestLauncher)
        if ($script:rc -ne 0) { Fail "push $hostLauncher" $out }
        Write-VabJobMarker $hostLog
        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostLog, $guestLog)
        if ($script:rc -ne 0) { Fail "push $hostLog" $out }

        $interp = Get-GuestInterpreterArgs $guestLauncher
        $out = Invoke-VmrunAuth (@('runProgramInGuest', $vmx) + $interp)
        if ($script:stopClock) { $out += "Its log in the guest: $guestLog" }
        if ($script:rc -ne 0) { Fail "run $guestLauncher" $out }

        if (Test-Path -LiteralPath $hostLog) { Remove-Item -LiteralPath $hostLog -Force }
        $out = Invoke-VmrunAuth @('copyFileFromGuestToHost', $vmx, $guestLog, $hostLog)
        if ($script:rc -ne 0) { Fail "pull $guestLog" $out }

        Complete-VabJob $leaf $guestLog $hostLog
    }

    'raw' {
        if ($Rest.Count -lt 1) { throw 'usage: raw <vmrunCommand> [args...]  (vmx path is inserted after the command)' }
        $vmArgs = @($Rest[0], $vmx)
        # PowerShell takes vmrun's own -noWait for the switch of this script; hand it on.
        if ($NoWait) { $vmArgs += '-noWait' }
        if ($Rest.Count -gt 1) { $vmArgs += $Rest[1..($Rest.Count - 1)] }
        if ($Rest[0] -eq 'start' -and $env:OS -eq 'Windows_NT' -and -not $env:VAB_RELAY) {
            $r = Invoke-VabDetached $PSCommandPath (@('raw') + $Rest + @('-Profile', $Profile))
            $r.Lines | ForEach-Object { Write-Host $_ }
            exit $r.Code
        }
        $out = Invoke-VmrunAuth $vmArgs
        Send-VabRelay $out
        # Copy the exit code: $script:rc is the same variable in script scope, and the guard's
        # vmrun list probe below would overwrite it.
        $rawRc = $script:rc
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        if ($rawRc -ne 0 -and $Rest[0] -in 'snapshot', 'deleteSnapshot' -and $vmEncryptionCred -and
            (($out -join ' ') -match 'Authentication for encrypted virtual machine failed')) {
            # Known issue: making or deleting a snapshot of a RUNNING encrypted VM fails with this
            # message even with a correct -vp. Do not blame the password; check power state instead.
            if (Test-VmRunning) {
                # Write-Host (not Write-Warning): the localized "WARNING:" prefix is mojibake in
                # non-UTF8 consoles, which is exactly where an agent reads this message.
                Write-Host 'WARN: making or deleting a snapshot of a RUNNING encrypted VM fails with an authentication error even when -vp is correct.'
                Write-Host 'WARN: the VM encryption password is probably fine. Suspend first, then do it, then start again:'
                Write-Host "WARN:   raw suspend -Profile <p>  ->  raw $($Rest[0]) <name> -Profile <p>  ->  raw start gui -Profile <p>"
                Write-Host 'WARN: do NOT re-enter the VM encryption password; it would risk destroying a working credential.'
            }
        }
        exit $rawRc
    }
}

