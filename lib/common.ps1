# Shared helpers for the vm-agent-bridge PowerShell backends. Dot-source this file.
# Nothing in here prints a password. Keep it that way.

Set-StrictMode -Version 2.0

# English messages from PowerShell and .NET on every Windows display language. It holds for the
# running script only. Programs (vmrun, VBoxManage, guest scripts) keep their own language.
# try: a container without culture data has no 'en-US', but speaks English already.
try { [Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]'en-US' } catch { }

function Resolve-VabHostPath([string]$Path) {
    # Full path of a file that need not exist. Relative to the current location of PowerShell, which
    # [IO.Path]::GetFullPath does not know: Set-Location does not change the process's directory.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($Path -match '[\\/]$' -and $full -notmatch '[\\/]$') { $full += [IO.Path]::DirectorySeparatorChar }
    return $full
}

function Join-VabCopyDest([string]$Source, [string]$Dest, [string]$Sep, [bool]$IsDir) {
    # A destination that is a folder ($IsDir) or ends with a separator gets the name of the source.
    if (-not $IsDir -and $Dest -notmatch '[\\/]$') { return $Dest }
    return $Dest.TrimEnd('\', '/') + $Sep + ($Source -split '[\\/]')[-1]
}

filter ConvertTo-VabLine {
    # Text of one output line. An empty line that a program writes to stderr arrives as an error
    # record without a message, which prints as its type name.
    $t = "$_"
    if ($t -eq 'System.Management.Automation.RemoteException') { '' } else { $t }
}

function Assert-VabChoice([string]$What, [string]$Value, [string[]]$Allowed) {
    if ($Allowed -notcontains $Value) { throw "Unknown $What '$Value'. Use one of: $($Allowed -join ', ')" }
}

function Exit-VabNotRunning([string]$Vm, [string]$State) {
    # push, pull, run, reboot and job stop here with the code that "status" uses for a VM that is off.
    Write-Error "VM '$Vm' is not running (state: $State)" -ErrorAction Continue
    exit 10
}

function Get-VabStatusTimeout {
    # Seconds the status probes may take. Override with VM_AGENT_BRIDGE_STATUS_TIMEOUT.
    $v = 0
    if ($env:VM_AGENT_BRIDGE_STATUS_TIMEOUT -and [int]::TryParse($env:VM_AGENT_BRIDGE_STATUS_TIMEOUT, [ref]$v) -and $v -gt 0) { return $v }
    return 45
}

function ConvertTo-VabNativeArgument([string]$Arg) {
    # CommandLineToArgvW quoting, so a secret containing spaces, quotes or trailing
    # backslashes reaches the program intact when the command line is built by hand.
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

function Invoke-VabTimed([string]$Exe, [string[]]$Arguments, [int]$TimeoutSec, [scriptblock]$GiveUp) {
    # Runs a program for at most $TimeoutSec seconds (0 = no limit). Hypervisor calls into a guest can block for
    # minutes when the guest cannot answer (WinRE, BSOD, guest halted in a kernel debugger).
    # $GiveUp is asked once a second: a text from it ends the program too, and becomes its output.
    # Returns Code (124 when it was ended), TimedOut and Lines.
    # Also the way to pass an argument that may hold a double quote, such as a password: Windows
    # PowerShell 5.1 does not escape it in "& program", and PowerShell 7.3 handles quotes differently.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-VabNativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $psi.Arguments = ''
    try {
        # Not ReadToEnd: a program that outlives $Exe can hold the pipes open. "vmrun start ... gui"
        # leaves the VMware window running, and ReadToEnd would wait until somebody closes it.
        $streams = @($p.StandardOutput, $p.StandardError | ForEach-Object {
            @{ Reader = $_; Buffer = (New-Object char[] 4096); Text = (New-Object Text.StringBuilder); Task = $null; Open = $true }
        })
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $ended = $null
        $asked = 0
        while ($true) {
            $waiting = @($streams | Where-Object { $_.Open })
            foreach ($s in $waiting) { if ($null -eq $s.Task) { $s.Task = $s.Reader.ReadAsync($s.Buffer, 0, 4096) } }
            if ($waiting) { [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($waiting | ForEach-Object { $_.Task }), 200) }
            else { [void]$p.WaitForExit(200) }
            foreach ($s in $waiting) {
                if (-not $s.Task.IsCompleted) { continue }
                $n = $s.Task.Result
                $s.Task = $null
                if ($n -gt 0) { [void]$s.Text.Append($s.Buffer, 0, $n) } else { $s.Open = $false }
            }
            if ($p.HasExited) {
                if (-not $waiting) { break }
                # What $Exe wrote is in the pipe by now and read at once; the rest is not its output.
                if ($null -eq $ended) { $ended = $clock.ElapsedMilliseconds }
                elseif ($clock.ElapsedMilliseconds - $ended -gt 2000) { break }
            } elseif ($TimeoutSec -gt 0 -and $clock.ElapsedMilliseconds -gt $TimeoutSec * 1000) {
                try { $p.Kill() } catch { }
                return [pscustomobject]@{ Code = 124; TimedOut = $true; Lines = @("no answer within ${TimeoutSec}s") }
            } elseif ($GiveUp -and $clock.ElapsedMilliseconds - $asked -gt 1000) {
                $asked = $clock.ElapsedMilliseconds
                $why = & $GiveUp
                if ($why) {
                    try { $p.Kill() } catch { }
                    return [pscustomobject]@{ Code = 124; TimedOut = $true; Lines = @([string]$why) }
                }
            }
        }
        $lines = @(($streams[0].Text.ToString() + $streams[1].Text.ToString()) -split "`r?`n" | Where-Object { $_ -ne '' })
        return [pscustomobject]@{ Code = $p.ExitCode; TimedOut = $false; Lines = $lines }
    } finally {
        $p.Dispose()
    }
}

function Invoke-VabDetached([string]$Script, [string[]]$Arguments) {
    # Runs one of the wrappers again in a hidden process that inherits no handles of this one, and
    # returns its Code and Lines (sent through a file, see Send-VabRelay). Windows only.
    # A program that stays open, such as the VMware window, would otherwise hold the output of this
    # process open, and a caller that reads it through a pipe would wait until the window is closed.
    # Marking the standard handles as not inheritable was not enough in PowerShell 5.1.
    $relay = [IO.Path]::GetTempFileName()
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $PSHOME $(if ($PSVersionTable.PSVersion.Major -le 5) { 'powershell.exe' } else { 'pwsh.exe' })
    $psi.Arguments = ((@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $Arguments | ForEach-Object { ConvertTo-VabNativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $true
    $psi.WindowStyle = 'Hidden'
    $psi.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    try {
        $env:VAB_RELAY = $relay
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.WaitForExit()
        return [pscustomobject]@{ Code = $p.ExitCode; Lines = @([IO.File]::ReadAllLines($relay)) }
    } finally {
        $env:VAB_RELAY = $null
        Remove-Item -LiteralPath $relay -Force -ErrorAction SilentlyContinue
    }
}

function Send-VabRelay([string[]]$Lines) {
    if ($env:VAB_RELAY) { [IO.File]::AppendAllText($env:VAB_RELAY, (($Lines -join "`r`n") + "`r`n")) }
}

function Assert-VabProfileName([string]$Name) {
    if ($Name -notmatch '^[A-Za-z0-9_-]{1,32}$') { throw "Invalid profile name '$Name'. Use 1 to 32 letters, digits, _ or -" }
}

function Get-VabConfigPath {
    if ($env:VM_AGENT_BRIDGE_CONFIG) { return $env:VM_AGENT_BRIDGE_CONFIG }
    if ($env:LOCALAPPDATA) { return (Join-Path $env:LOCALAPPDATA 'vm-agent-bridge\config.json') }
    return (Join-Path $HOME '.config/vm-agent-bridge/config.json')
}

function Get-VabConfig {
    $path = Get-VabConfigPath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "vm-agent-bridge config not found at '$path'. The user must run setup/windows/New-GuestCredential.ps1 first."
    }
    $cfg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in 'backend', 'vm', 'credDir', 'profiles') {
        if (-not ($cfg.PSObject.Properties.Name -contains $k)) { throw "config '$path' is missing the '$k' field" }
    }
    if (-not ($cfg.PSObject.Properties.Name -contains 'guestOS')) {
        $cfg | Add-Member -NotePropertyName guestOS -NotePropertyValue 'windows'
    }
    if (-not ($cfg.PSObject.Properties.Name -contains 'guestWorkDir')) {
        $default = if ($cfg.guestOS -eq 'windows') { 'C:\Users\Public\vm-agent-bridge' } else { '/tmp/vm-agent-bridge' }
        $cfg | Add-Member -NotePropertyName guestWorkDir -NotePropertyValue $default
    }
    $cfg | Add-Member -NotePropertyName _path -NotePropertyValue $path -Force
    return $cfg
}

function Get-VabProfile($cfg, [string]$Name) {
    $p = $cfg.profiles.PSObject.Properties[$Name]
    if (-not $p) {
        $defined = ($cfg.profiles.PSObject.Properties | ForEach-Object { $_.Name }) -join ', '
        throw "Profile '$Name' is not defined in $($cfg._path). Defined profiles: $defined"
    }
    return $p.Value
}

function Get-VabCredential($cfg, [string]$ProfileName) {
    # Returns a PSCredential. Callers must never write its password to output.
    $p = Get-VabProfile $cfg $ProfileName
    switch ($p.store) {
        'dpapi' {
            $file = Join-Path $cfg.credDir $p.ref
            if (-not (Test-Path -LiteralPath $file)) {
                throw "Credential file for profile '$ProfileName' does not exist ($file). The user must create it: setup/windows/New-GuestCredential.ps1 -Profile $ProfileName"
            }
            $cred = Import-Clixml -LiteralPath $file
            if ($cred -isnot [System.Management.Automation.PSCredential]) { throw "'$file' does not contain a PSCredential" }
            return $cred
        }
        default { throw "Credential store '$($p.store)' is not supported by the PowerShell backends. Use 'dpapi'." }
    }
}

function Get-VabVmEncryptionCredential($cfg) {
    # Optional VMware encrypted-image credential. This is separate from the guest account.
    # The config contains only the reference; the DPAPI-protected PSCredential stays local.
    if (-not ($cfg.PSObject.Properties.Name -contains 'vmEncryption') -or
        $null -eq $cfg.vmEncryption) { return $null }
    $entry = $cfg.vmEncryption
    if ($entry.store -ne 'dpapi') {
        throw "VM encryption store '$($entry.store)' is not supported here. Use setup/windows/New-VmEncryptionCredential.ps1."
    }
    if ([string]::IsNullOrWhiteSpace($entry.ref) -or $entry.ref -match '[\\/]') {
        throw 'Invalid vmEncryption.ref; expected a credential filename without a directory.'
    }
    $file = Join-Path $cfg.credDir $entry.ref
    if (-not (Test-Path -LiteralPath $file)) {
        throw "VM encryption credential not found ($file). The user must create it with setup/windows/New-VmEncryptionCredential.ps1."
    }
    $cred = Import-Clixml -LiteralPath $file
    if ($cred -isnot [System.Management.Automation.PSCredential]) { throw "'$file' does not contain a PSCredential" }
    return $cred
}

function Get-VabGuestPath($cfg, [string]$Leaf) {
    if ($cfg.guestOS -eq 'windows') { return ($cfg.guestWorkDir.TrimEnd('\') + '\' + $Leaf) }
    return ($cfg.guestWorkDir.TrimEnd('/') + '/' + $Leaf)
}

function Get-VabJobDir {
    # Host-side folder for generated launchers and pulled logs. Kept short on purpose:
    # long host paths make hypervisor file copies fail.
    $d = Join-Path (Split-Path -Parent (Get-VabConfigPath)) 'jobs'
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return $d
}

function New-VabLauncherText($cfg, [string]$GuestScript, [string]$GuestLog) {
    # Text of a tiny launcher that runs $GuestScript inside the guest, sends stdout+stderr
    # to $GuestLog and appends "RC=<exit code>". Windows: .cmd; Linux: .sh
    if ($cfg.guestOS -eq 'windows') {
        # cmd.exe reads the launcher in the guest's own code page, so such a path would not be found.
        if ("$GuestScript$GuestLog" -match '[^\x00-\x7F]') { throw "For a Windows guest the script name and the guest work folder must be plain ASCII ('$GuestScript')" }
        $ext = [IO.Path]::GetExtension($GuestScript).ToLowerInvariant()
        switch ($ext) {
            '.ps1' { $inner = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$GuestScript`"" }
            # A cmd.exe of its own: after "call", a plain "exit 6" in the script would end the launcher
            # too, before it writes the RC= line.
            { $_ -in '.cmd', '.bat' } { $inner = "cmd.exe /d /s /c `"`"$GuestScript`"`"" }
            default { throw "Unsupported guest script extension '$ext' for a Windows guest (use .ps1, .cmd or .bat)" }
        }
        # Note the space before >>: "RC=0>>" would be parsed by cmd as a handle redirect.
        # "echo." puts RC= on a line of its own when the script's output has no final newline.
        return "@echo off`r`n$inner > `"$GuestLog`" 2>&1`r`nset `"vab_rc=%ERRORLEVEL%`"`r`necho.>> `"$GuestLog`"`r`necho RC=%vab_rc% >> `"$GuestLog`"`r`n"
    }
    # Linux guest: run the script with the interpreter named on its first line, or /bin/sh when
    # it has no #! line. Same text as vab_launcher_text in common.sh; keep the two in step.
    return "#!/bin/sh`ni=`$(sed -n '1s/^#![[:space:]]*//p' '$GuestScript' | tr -d '\r')`n`${i:-/bin/sh} '$GuestScript' > '$GuestLog' 2>&1`nr=`$?`n[ `"`$(tail -c 1 '$GuestLog' | wc -l)`" -eq 1 ] || echo >> '$GuestLog'`necho RC=`$r >> '$GuestLog'`n"
}

function Assert-VabJobScriptName([string]$Leaf) {
    # The launcher puts the name between quotes. The log of "x" is x.log, so a script called
    # x.log would be overwritten by its own log.
    if ($Leaf -match '[''"%]') { throw "Job script name must not contain a quote or % ('$Leaf')" }
    if ($Leaf -match '\.log$') { throw "Job script name must not end in .log, that is the name of its log ('$Leaf')" }
}

function Write-VabJobMarker([string]$HostLog) {
    # Copied over the guest log before the launcher runs. Without it a launcher that never starts, or
    # that cannot write the log, would hand back the log of an earlier job with the same name.
    Write-VabTextFile $HostLog "vm-agent-bridge: job submitted, the launcher has not written this log yet`n"
}

function Write-VabTextFile([string]$Path, [string]$Content, [switch]$Unix) {
    $enc = if ($Unix) { New-Object System.Text.UTF8Encoding($false) } else { [System.Text.Encoding]::ASCII }
    [IO.File]::WriteAllText($Path, $Content, $enc)
}

function Get-VabExitCodeFromLog([string]$LogText) {
    # The last RC= line is the launcher's. An earlier one was printed by the script itself.
    $all = [regex]::Matches($LogText, '(?m)^RC=(-?\d+)\s*$')
    if ($all.Count -eq 0) { return $null }
    $code = [long]$all[$all.Count - 1].Groups[1].Value
    if ($code -gt [int]::MaxValue) { $code -= 4294967296 }   # an NTSTATUS written as unsigned
    return [int]$code
}

function Complete-VabJob([string]$Leaf, [string]$GuestLog, [string]$HostLog, [int]$WithoutResult = 1) {
    # Prints the log of a job and ends the script with the exit code found in it, or with
    # $WithoutResult when there is none.
    $log = "$(Get-Content -LiteralPath $HostLog -Raw -Encoding UTF8)"   # in quotes: $null for an empty file
    Write-Host "---- $Leaf (guest log: $GuestLog, host copy: $HostLog) ----"
    Write-Host $log.TrimEnd()
    Write-Host '----'
    $code = Get-VabExitCodeFromLog $log
    if ($null -eq $code) { Write-Warning 'No RC= line in log; the launcher did not finish normally.'; exit $WithoutResult }
    exit $code
}

function Get-VabLauncherExtension($cfg) {
    if ($cfg.guestOS -eq 'windows') { return '.launcher.cmd' }
    return '.launcher.sh'
}

# ---- "Session" line of status (Windows guests). It tells whether somebody is logged on to the
# desktop, by explorer.exe. Information only: it never changes the exit code of status.

function Format-VabSession([string[]]$Owners) {
    # One entry per explorer.exe found in the guest; '' when its owner is not known.
    if ($null -eq $Owners -or $Owners.Count -eq 0) { return 'none (no explorer.exe: nobody is logged on to the desktop)' }
    $named = @($Owners | Where-Object { $_ } | Sort-Object -Unique)
    if ($named.Count -eq 0) { return 'explorer.exe runs (its owner is not shown to this account)' }
    return 'explorer.exe runs as ' + ($named -join ', ')
}

function Get-VabSessionFromProcessList([string[]]$Lines) {
    # vmrun listProcessesInGuest: "pid=1234, owner=PC\bob, cmd=C:\Windows\Explorer.EXE"
    $procs = @($Lines | Where-Object { $_ -match '^pid=\d+' })
    if ($procs.Count -eq 0) { return 'unknown (the process list has no "pid=" lines)' }
    $owners = @()
    foreach ($l in $procs) {
        if ($l -match '^pid=\d+, owner=(.*), cmd="?([A-Za-z]:\\Windows\\)?explorer\.exe("|\s|$)') { $owners += $Matches[1].Trim() }
    }
    return Format-VabSession $owners
}

function Get-VabSessionFromTasklist([string[]]$Lines) {
    # tasklist /fo csv /nh /fi "IMAGENAME eq explorer.exe":  "explorer.exe","5012","Console","1","123,456 K"
    # Without a match tasklist prints one translated information line, so only the rows count.
    $sessions = @()
    foreach ($l in $Lines) {
        if ($l -match '^"explorer\.exe","\d+","([^"]*)","(\d+)"') { $sessions += ('{0} (#{1})' -f $Matches[1], $Matches[2]) }
    }
    if ($sessions.Count -eq 0) { return Format-VabSession @() }
    return 'explorer.exe runs in session ' + (@($sessions | Sort-Object -Unique) -join ', ')
}
