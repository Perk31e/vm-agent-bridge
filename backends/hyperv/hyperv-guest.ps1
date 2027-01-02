<#
.SYNOPSIS
    vm-agent-bridge backend for Hyper-V using PowerShell Direct (Windows host, Windows guest).

.DESCRIPTION
    Same verbs as the other wrappers: status, push, pull, run, reboot, job, raw.
    PowerShell Direct (Invoke-Command -VMName / New-PSSession -VMName) takes a PSCredential object,
    so the password never touches a command line or a file. This is the cleanest backend.

    Requirements: run from an elevated PowerShell on the Hyper-V host; Windows guest with Hyper-V
    integration services; `vm` in config.json is the Hyper-V VM name.

    `job` works like the other backends: the script and a small launcher are copied into the guest
    work folder, the launcher sends stdout+stderr to a log and appends "RC=<exit code>", and the log
    is copied back. The wrapper exits with the guest script's exit code.

.NOTES
    Verified on: Windows 11 Pro host (Hyper-V), Windows 11 26H2 guest, with an administrator and
    with a standard (Users only) guest account.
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
# of it is translated by Windows. A refused login gives 11 and a lost connection 13, see
# Get-FailureCode.
trap { $failure = $_.Exception; Write-Error (Get-FailureText $failure) -ErrorAction Continue; exit (Get-FailureCode $failure) }
. (Join-Path $PSScriptRoot '..\..\lib\common.ps1')
Assert-VabChoice 'command' $Command @('status', 'push', 'pull', 'run', 'reboot', 'job', 'raw')
if ($null -eq $Rest) { $Rest = @() }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Error 'PowerShell Direct requires an elevated (Administrator) PowerShell on the Hyper-V host.' -ErrorAction Continue; exit 12 }
if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { Write-Error 'Hyper-V PowerShell module not available.' -ErrorAction Continue; exit 12 }

$cfg = Get-VabConfig
if ($cfg.backend -ne 'hyperv') { Write-Warning "config.json says backend '$($cfg.backend)' but you are calling the hyperv wrapper" }
$vmName = $cfg.vm

function Assert-VmRunning {
    $s = "$((Get-VM -Name $vmName -ErrorAction Stop).State)"
    if ($s -ne 'Running') { Exit-VabNotRunning $vmName $s }
}

function Get-FailureText([Exception]$Failure) {
    # Windows translates some messages of these types whatever language PowerShell is set to.
    $type = $Failure.GetType().Name
    if ($type -notin 'PSDirectException', 'PSRemotingTransportException', 'PSRemotingDataStructureException' -or
        $Failure.Message -notmatch '[^\x00-\x7F]') { return $Failure.Message }
    if ($type -eq 'PSDirectException') { return "PowerShell Direct could not log in to the guest ($type)." }
    return "The connection to the guest was lost: it is restarting, shutting down or not ready ($type)."
}

function Get-FailureCode([Exception]$Failure, $Uptime = $null) {
    # Only a PSDirectException can be a refused login; its message is translated by Windows. The
    # other types mean that the guest did not answer: booting, in recovery, hung, or gone during
    # the call. Everything else is an ordinary error.
    $type = $Failure.GetType().Name
    if ($type -in 'PSRemotingTransportException', 'PSRemotingDataStructureException') { return 13 }
    if ($type -ne 'PSDirectException') { return 1 }
    # A guest that is shutting down refuses a correct password too, with the same error and a
    # good heartbeat. Watch the VM for 10 s, without another login: if it goes down or
    # restarts, the credential was not the problem.
    $atFailure = (Get-VM -Name $vmName).Uptime
    if ($null -eq $Uptime) { $Uptime = $atFailure }
    for ($i = 0; $i -lt 20; $i++) {
        $now = Get-VM -Name $vmName
        if ($now.State -ne 'Running' -or $now.Uptime -lt $Uptime -or "$($now.Heartbeat)" -notlike 'Ok*') { return 13 }
        Start-Sleep -Milliseconds 500
    }
    # So does a guest that has just started: logins begun 3 to 10 s after the start were refused, and
    # the answer came up to 46 s after it. Every field of the exception is the same as for a wrong
    # password, so only the uptime tells the two apart. The 10 s above also keep a caller that tries again from
    # locking the account if the password really is wrong.
    if ($atFailure.TotalSeconds -lt 90) {
        [Console]::Error.WriteLine('vm-agent-bridge: the login was refused less than 90 s after the VM started. That happens with a correct password too. Wait a minute and try once more; if it is refused again, the password is wrong.')
        return 13
    }
    return 11
}

function Copy-FromGuest($Session, [string]$GuestFile, [string]$HostFile) {
    # Copy-Item -FromSession reads [ and ] as a pattern, also with -LiteralPath. Such a file is
    # copied inside the guest to a plain name first.
    $from = $GuestFile
    $isTemp = $GuestFile -match '[\[\]]'
    if ($isTemp) {
        $from = Invoke-Command -Session $Session -ErrorAction Stop -ArgumentList $GuestFile -ScriptBlock {
            param($p)
            $t = Join-Path $env:TEMP ('vab-' + [Guid]::NewGuid().ToString('N') + '.tmp')
            Copy-Item -LiteralPath $p -Destination $t -Force -ErrorAction Stop
            $t
        }
    }
    try { Copy-Item -LiteralPath $from -Destination $HostFile -FromSession $Session -Force }
    finally {
        if ($isTemp) { Invoke-Command -Session $Session -ArgumentList $from -ScriptBlock { param($t) Remove-Item -LiteralPath $t -Force } -ErrorAction SilentlyContinue }
    }
}

function New-GuestSession {
    Assert-VmRunning
    $cred = Get-VabCredential $cfg $Profile
    return New-PSSession -VMName $vmName -Credential $cred -ErrorAction Stop
}

switch ($Command) {

    'status' {
        $vm = Get-VM -Name $vmName -ErrorAction Stop
        Write-Host ("VM        : {0}" -f $vmName)
        Write-Host ("Power     : {0}" -f $vm.State)
        Write-Host ("Heartbeat : {0}" -f $vm.Heartbeat)
        # After "reboot" the guest keeps answering for several seconds before it goes down, so
        # "Auth OK" alone does not prove the restart is over. A small uptime does.
        $uptime = $vm.Uptime   # a copy: the property of $vm keeps counting
        Write-Host ("Uptime    : {0}" -f $uptime)
        if ($vm.State -ne 'Running') { exit 10 }
        # Before the try: a missing credential file is not a failed login (11).
        $cred = Get-VabCredential $cfg $Profile
        try {
            $who = Invoke-Command -VMName $vmName -Credential $cred -ScriptBlock { whoami } -ErrorAction Stop
            Write-Host ("Auth ({0}) : OK ({1})" -f $Profile, $who)
        } catch {
            $reason = Get-FailureText $_.Exception
            # Here any error other than a refused login means that the guest did not answer. The
            # heartbeat does not show that, because the call can take 30 s to fail and the guest may
            # be up by then.
            if ((Get-FailureCode $_.Exception $uptime) -ne 11) {
                Write-Host ("Auth ({0}) : UNREACHABLE - heartbeat {1} - {2}" -f $Profile, (Get-VM -Name $vmName).Heartbeat, $reason)
                exit 13
            }
            Write-Host ("Auth ({0}) : FAILED - {1}" -f $Profile, $reason)
            exit 11
        }
        # One more guest call, after the login has worked. Whatever it returns, status stays 0.
        try {
            $owners = @(Invoke-Command -VMName $vmName -Credential $cred -ErrorAction Stop -ScriptBlock {
                foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)) {
                    $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction SilentlyContinue
                    if ($null -ne $o -and $o.ReturnValue -eq 0) { "$($o.Domain)\$($o.User)" } else { '' }
                }
            })
            Write-Host ("Session   : {0}" -f (Format-VabSession ([string[]]$owners)))
        } catch {
            Write-Host ("Session   : unknown ({0})" -f (Get-FailureText $_.Exception))
        }
        exit 0
    }

    'push' {
        if ($Rest.Count -ne 2) { throw 'usage: push <hostPath> <guestPath>' }
        $hostPath = (Resolve-Path -LiteralPath $Rest[0]).Path
        $s = New-GuestSession
        try {
            $dest = Invoke-Command -Session $s -ErrorAction Stop -ArgumentList $Rest[1], ([IO.Path]::GetFileName($hostPath)) -ScriptBlock {
                param($d, $leaf)
                if ($d -match '[\\/]$' -or (Test-Path -LiteralPath $d -PathType Container)) { $d = $d.TrimEnd('\', '/') + '\' + $leaf }
                $dir = [IO.Path]::GetDirectoryName($d)
                if ($dir) { [void][IO.Directory]::CreateDirectory($dir) }
                $d
            }
            Copy-Item -LiteralPath $hostPath -Destination $dest -ToSession $s -Force
            Write-Host "pushed $hostPath -> $dest"
        } finally { Remove-PSSession $s }
        exit 0
    }

    'pull' {
        if ($Rest.Count -ne 2) { throw 'usage: pull <guestPath> <hostPath>' }
        $dest = Resolve-VabHostPath $Rest[1]
        $dest = Join-VabCopyDest $Rest[0] $dest '\' (Test-Path -LiteralPath $dest -PathType Container)
        $s = New-GuestSession
        try {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
            Copy-FromGuest $s $Rest[0] $dest
            Write-Host "pulled $($Rest[0]) -> $dest"
        } finally { Remove-PSSession $s }
        exit 0
    }

    'run' {
        if ($Rest.Count -ne 1) { throw 'usage: run <guestScriptPath> [-NoWait]' }
        $s = New-GuestSession
        try {
            # No "exit" in here: in a remote script block it ends the block and the code is lost.
            # The exit code travels back as data instead.
            $sb = {
                param($p)
                if ([IO.Path]::GetExtension($p).ToLowerInvariant() -eq '.ps1') {
                    $lines = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $p 2>&1
                } else {
                    $lines = & cmd.exe /c $p 2>&1
                }
                [pscustomobject]@{ VabExitCode = $LASTEXITCODE; VabLines = @($lines | ForEach-Object { "$_" -replace '^System\.Management\.Automation\.RemoteException$', '' }) }
            }
            if ($NoWait) {
                # A background job would be torn down with the session in "finally" below. A process
                # created through WMI is not a child of the session, so it keeps running.
                $started = Invoke-Command -Session $s -ScriptBlock {
                    param($p)
                    if ([IO.Path]::GetExtension($p).ToLowerInvariant() -eq '.ps1') {
                        $commandLine = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$p`""
                    } else {
                        $commandLine = "cmd.exe /c `"$p`""
                    }
                    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $commandLine }
                    [pscustomobject]@{ VabReturn = $r.ReturnValue; VabPid = $r.ProcessId }
                } -ArgumentList $Rest[0]
                if ($null -eq $started -or $started.VabReturn -ne 0) {
                    $why = 'no result'
                    if ($null -ne $started) { $why = "Win32_Process.Create returned $($started.VabReturn)" }
                    Write-Host "could not start $($Rest[0]) in the guest: $why"
                    exit 1
                }
                Write-Host "started (no wait), guest pid $($started.VabPid)"
                exit 0
            }
            $result = Invoke-Command -Session $s -ScriptBlock $sb -ArgumentList $Rest[0]
            if ($null -eq $result) { Write-Host 'the guest returned no result'; exit 1 }
            $result.VabLines | ForEach-Object { Write-Host $_ }
            $code = 1
            if ($null -ne $result.VabExitCode) { $code = [int]$result.VabExitCode }
            exit $code
        } finally { Remove-PSSession $s }
    }

    'reboot' {
        Assert-VmRunning
        $cred = Get-VabCredential $cfg $Profile
        # A few seconds of delay, so this call returns before the guest drops the connection.
        $shutdownRc = Invoke-Command -VMName $vmName -Credential $cred -ScriptBlock { shutdown.exe /r /t 5 | Out-Null; $LASTEXITCODE } -ErrorAction Stop
        if ($shutdownRc -ne 0) { Write-Host "shutdown.exe in the guest returned $shutdownRc; the reboot was not scheduled."; exit 1 }
        Write-Host 'reboot requested. The guest still answers for a few seconds. Poll "status" until Uptime has dropped AND Auth is OK (Heartbeat may stay OkApplicationsUnknown).'
        exit 0
    }

    'job' {
        if ($Rest.Count -ne 1) { throw 'usage: job <hostScript.ps1|.cmd|.bat> [-Profile p]' }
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

        # Same launcher as the other backends: the script runs as a file, so "exit 7" inside it
        # means 7 here, and its output goes to a log that is read back as UTF-8.
        Write-VabTextFile $hostLauncher (New-VabLauncherText $cfg $guestScript $guestLog)
        $s = New-GuestSession
        try {
            Invoke-Command -Session $s -ScriptBlock {
                param($d)
                if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            } -ArgumentList $cfg.guestWorkDir
            Copy-Item -LiteralPath $hostScript -Destination $guestScript -ToSession $s -Force
            Copy-Item -LiteralPath $hostLauncher -Destination $guestLauncher -ToSession $s -Force
            Write-VabJobMarker $hostLog
            Copy-Item -LiteralPath $hostLog -Destination $guestLog -ToSession $s -Force
            Invoke-Command -Session $s -ScriptBlock { param($l) & cmd.exe /c $l | Out-Null } -ArgumentList $guestLauncher
            if (Test-Path -LiteralPath $hostLog) { Remove-Item -LiteralPath $hostLog -Force }
            Copy-FromGuest $s $guestLog $hostLog
        } finally { Remove-PSSession $s }

        Complete-VabJob $leaf $guestLog $hostLog
    }

    'raw' {
        if ($Rest.Count -lt 1) { throw 'usage: raw <powershell command text>  (runs in the guest)' }
        $cred = Get-VabCredential $cfg $Profile
        $text = $Rest -join ' '
        Assert-VmRunning
        # A program that writes to stderr has not failed; its exit code decides. An error of a
        # PowerShell command, like Get-Item for a missing file, gives 1.
        $result = Invoke-Command -VMName $vmName -Credential $cred -ArgumentList $text -ScriptBlock {
            param($t)
            $ErrorActionPreference = 'Continue'
            $global:LASTEXITCODE = 0
            $failed = $false
            $items = @(& ([scriptblock]::Create($t)) 2>&1 | ForEach-Object {
                if ($_ -is [System.Management.Automation.ErrorRecord]) {
                    if ($_.FullyQualifiedErrorId -notlike 'NativeCommandError*') { $failed = $true }
                    "$_" -replace '^System\.Management\.Automation\.RemoteException$', ''
                } else { $_ }
            })
            $code = $global:LASTEXITCODE
            if ($code -eq 0 -and $failed) { $code = 1 }
            [pscustomobject]@{ VabExitCode = $code; VabLines = @($items | Out-String -Stream -Width 4096 | ForEach-Object { $_.TrimEnd() }) }
        }
        $result.VabLines | ForEach-Object { Write-Host $_ }
        exit ([int]$result.VabExitCode)
    }
}
