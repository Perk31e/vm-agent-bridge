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
trap { Write-Error "$($_.Exception.Message)" -ErrorAction Continue; exit 1 }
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

function ConvertTo-VabNativeArgument([string]$Arg) {
    # CommandLineToArgvW quoting, so a secret containing spaces, quotes or trailing
    # backslashes reaches vmrun intact when the command line is built by hand.
    if ($Arg -ne '' -and $Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') { [void]$sb.Append('\' * ($bs * 2 + 1)); [void]$sb.Append('"'); $bs = 0; continue }
        if ($bs) { [void]$sb.Append('\' * $bs); $bs = 0 }
        [void]$sb.Append($ch)
    }
    if ($bs) { [void]$sb.Append('\' * ($bs * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-VmrunTimed([string[]]$VmArgs, [int]$TimeoutSec) {
    # Same call as "& $vmrun @VmArgs", but bounded. vmrun guest operations block for minutes
    # when the guest agent cannot answer (WinRE, BSOD, guest halted in a kernel debugger).
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $vmrun
    $psi.Arguments = (($VmArgs | ForEach-Object { ConvertTo-VabNativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $psi.Arguments = ''
    try {
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch { }
            $script:rc = 124
            $script:timedOut = $true
            return @("vmrun did not answer within ${TimeoutSec}s")
        }
        $p.WaitForExit()
        $script:rc = $p.ExitCode
        return @(($stdout.Result + $stderr.Result) -split "`r?`n" | Where-Object { $_ -ne '' })
    } finally {
        $p.Dispose()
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
        if ($TimeoutSec -gt 0) {
            $out = Invoke-VmrunTimed $vmArgs $TimeoutSec
        } else {
            # Windows PowerShell 5.1 turns redirected stderr into error records, and with 'Stop' the
            # first one would end the script before the exit code is read.
            $ErrorActionPreference = 'Continue'
            # catch/throw: a vmrun that cannot be started must still stop the script. Without it
            # "reboot" reported success and "status" a VM that is off.
            try { $out = & $vmrun @vmArgs 2>&1 } catch { throw }
            $script:rc = $LASTEXITCODE
        }
    } finally {
        $encryptionPw = $null
        $vmArgs = $null
    }
    return @($out | ForEach-Object { "$_" })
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

function Get-VabStatusTimeout {
    # Seconds the status probes may take. Override with VM_AGENT_BRIDGE_STATUS_TIMEOUT.
    $v = 0
    if ($env:VM_AGENT_BRIDGE_STATUS_TIMEOUT -and [int]::TryParse($env:VM_AGENT_BRIDGE_STATUS_TIMEOUT, [ref]$v) -and $v -gt 0) { return $v }
    return 45
}

function Fail([string]$What, [string[]]$Output) {
    $text = ($Output -join "`n").Trim()
    # Without "Continue" Write-Error ends the script with 1 and the code below is never used.
    Write-Error "$What failed (vmrun exit $script:rc)$(if ($text) { ": $text" })" -ErrorAction Continue
    $code = 1
    if ($script:rc) { $code = $script:rc }
    exit $code
}

function Ensure-GuestWorkDir {
    $out = Invoke-VmrunAuth @('directoryExistsInGuest', $vmx, $cfg.guestWorkDir)
    $text = ($out -join ' ').Trim()
    if ($text -match 'The directory exists') { return }
    if ($script:rc -ne 0 -and $text -notmatch 'not exist') {
        # Stop at the first refused login: every further call would be one more failed login and
        # could lock the guest account. Same codes as vmrun-guest.sh.
        if ($text -match 'Invalid user name or password') { $script:rc = 11 }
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
        return @('C:\Windows\System32\cmd.exe', "/c $GuestScript")
    }
    return @('/bin/sh', $GuestScript)
}

switch ($Command) {

    'status' {
        $running = Invoke-VmrunPlain @('list')
        $isRunning = @($running | Where-Object { $_ -ieq $vmx }).Count -gt 0
        Write-Host ("VM        : {0}" -f $vmx)
        Write-Host ("Power     : {0}" -f $(if ($isRunning) { 'running' } else { 'not running' }))
        if (-not $isRunning) { exit 10 }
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
            Write-Host ("Auth ({0}) : FAILED - {1}" -f $Profile, $probeText)
            exit 11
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
        if ($hostPath.Length -gt 200) { Write-Warning 'Host path is very long; vmrun copies have been seen to fail on long paths.' }
        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostPath, $Rest[1])
        if ($script:rc -ne 0) { Fail "push $hostPath -> $($Rest[1])" $out }
        Write-Host "pushed $hostPath -> $($Rest[1])"
        exit 0
    }

    'pull' {
        if ($Rest.Count -ne 2) { throw 'usage: pull <guestPath> <hostPath>' }
        $hostPath = [IO.Path]::GetFullPath($Rest[1])
        $out = Invoke-VmrunAuth @('copyFileFromGuestToHost', $vmx, $Rest[0], $hostPath)
        if ($script:rc -ne 0) { Fail "pull $($Rest[0]) -> $hostPath" $out }
        Write-Host "pulled $($Rest[0]) -> $hostPath"
        exit 0
    }

    'run' {
        if ($Rest.Count -ne 1) { throw 'usage: run <guestScriptPath> [-NoWait]' }
        $interp = Get-GuestInterpreterArgs $Rest[0]
        $vmArgs = @('runProgramInGuest', $vmx)
        if ($NoWait) { $vmArgs += '-noWait' }
        $vmArgs += $interp
        $out = Invoke-VmrunAuth $vmArgs
        if ($script:rc -ne 0) { Fail "run $($Rest[0])" $out }
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        exit 0
    }

    'reboot' {
        $out = Invoke-VmrunPlain @('reset', $vmx, 'soft')
        if ($script:rc -ne 0) { Fail 'reboot (reset soft)' $out }
        Write-Host 'reboot requested (graceful, via VMware Tools). Poll "status" until Tools is running again.'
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

        Ensure-GuestWorkDir
        Write-VabTextFile $hostLauncher (New-VabLauncherText $cfg $guestScript $guestLog) -Unix:($cfg.guestOS -ne 'windows')

        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostScript, $guestScript)
        if ($script:rc -ne 0) { Fail "push $hostScript" $out }
        $out = Invoke-VmrunAuth @('copyFileFromHostToGuest', $vmx, $hostLauncher, $guestLauncher)
        if ($script:rc -ne 0) { Fail "push $hostLauncher" $out }

        $interp = Get-GuestInterpreterArgs $guestLauncher
        $out = Invoke-VmrunAuth (@('runProgramInGuest', $vmx) + $interp)
        if ($script:rc -ne 0) { Fail "run $guestLauncher" $out }

        if (Test-Path -LiteralPath $hostLog) { Remove-Item -LiteralPath $hostLog -Force }
        $out = Invoke-VmrunAuth @('copyFileFromGuestToHost', $vmx, $guestLog, $hostLog)
        if ($script:rc -ne 0) { Fail "pull $guestLog" $out }

        $log = Get-Content -LiteralPath $hostLog -Raw -Encoding UTF8
        Write-Host "---- $leaf (guest log: $guestLog, host copy: $hostLog) ----"
        Write-Host $log.TrimEnd()
        Write-Host '----'
        $code = Get-VabExitCodeFromLog $log
        if ($null -eq $code) { Write-Warning 'No RC= line in log; the launcher did not finish normally.'; exit 1 }
        exit $code
    }

    'raw' {
        if ($Rest.Count -lt 1) { throw 'usage: raw <vmrunCommand> [args...]  (vmx path is inserted after the command)' }
        $vmArgs = @($Rest[0], $vmx)
        if ($Rest.Count -gt 1) { $vmArgs += $Rest[1..($Rest.Count - 1)] }
        $out = Invoke-VmrunAuth $vmArgs
        # Copy the exit code: $script:rc is the same variable in script scope, and the guard's
        # vmrun list probe below would overwrite it.
        $rawRc = $script:rc
        if ($out) { $out | ForEach-Object { Write-Host $_ } }
        if ($rawRc -ne 0 -and $Rest[0] -eq 'snapshot' -and $vmEncryptionCred -and
            (($out -join ' ') -match 'Authentication for encrypted virtual machine failed')) {
            # Known issue: snapshotting a RUNNING encrypted VM fails with this message even
            # with a correct -vp. Do not blame the password; check power state instead.
            $running = @(Invoke-VmrunPlain @('list') | Where-Object { $_ -ieq $vmx }).Count -gt 0
            if ($running) {
                # Write-Host (not Write-Warning): the localized "WARNING:" prefix is mojibake in
                # non-UTF8 consoles, which is exactly where an agent reads this message.
                Write-Host 'WARN: snapshot of a RUNNING encrypted VM fails with an authentication error even when -vp is correct.'
                Write-Host 'WARN: the VM encryption password is probably fine. Suspend first, then snapshot, then resume:'
                Write-Host 'WARN:   raw suspend -Profile <p>  ->  raw snapshot <name> -Profile <p>  ->  raw start gui -Profile <p>'
                Write-Host 'WARN: do NOT re-enter the VM encryption password; it would risk destroying a working credential.'
            }
        }
        exit $rawRc
    }
}

