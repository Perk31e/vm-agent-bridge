# Invoke-VabTimed and "vmrun-guest.ps1 raw start" with a program that ends and leaves a child running
# with its output handles, as "vmrun start ... gui" does. No VM and no credential store is used.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path (Join-Path $root 'lib') 'common.ps1')
$isWin = $env:OS -eq 'Windows_NT'
$ps = (Get-Process -Id $PID).Path
$dir = Join-Path ([IO.Path]::GetTempPath()) ('vab-out-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
$failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name - $Detail"; $script:failed++ }
}
$old = $env:VMRUN, $env:VM_AGENT_BRIDGE_CONFIG
try {
    $exe = Join-Path $dir $(if ($isWin) { 'vmrun.cmd' } else { 'vmrun' })
    if ($isWin) { [IO.File]::WriteAllText($exe, "@echo off`r`necho started`r`necho note>&2`r`nstart /b ping -n 25 127.0.0.1`r`nexit /b 3`r`n") }
    else { [IO.File]::WriteAllText($exe, "#!/bin/sh`necho started`necho note >&2`nsleep 25 &`nexit 3`n"); & chmod +x $exe }

    $t = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-VabTimed $exe @() 0
    Check 'a child that stays open does not hold the call' ($t.Elapsed.TotalSeconds -lt 15) "$($t.Elapsed)"
    Check 'its exit code and both streams arrive' ($r.Code -eq 3 -and $r.Lines -contains 'started' -and ($r.Lines -join '|') -match 'note') "$($r.Code): $($r.Lines -join '|')"

    $big = Join-Path $dir 'big.ps1'
    [IO.File]::WriteAllText($big, "1..20000 | ForEach-Object { `"line `$_`" }; [Console]::Error.WriteLine('end'); exit 5")
    $r = Invoke-VabTimed $ps @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $big) 0
    Check 'a long output is complete' ($r.Code -eq 5 -and $r.Lines.Count -eq 20001 -and $r.Lines[19999] -eq 'line 20000') "$($r.Code), $($r.Lines.Count) lines"
    $t.Restart()
    $r = Invoke-VabTimed $ps @('-NoProfile', '-Command', 'Start-Sleep 30') 3
    Check 'the time limit still works' ($r.TimedOut -and $r.Code -eq 124 -and $t.Elapsed.TotalSeconds -lt 12) "$($r.Code) after $($t.Elapsed)"

    # The whole wrapper, read through a pipe as an agent does.
    (New-Object Management.Automation.PSCredential 'u', (ConvertTo-SecureString 'x' -AsPlainText -Force)) |
        Export-Clixml -LiteralPath (Join-Path $dir 'd.cred')
    $env:VMRUN = $exe; $env:VM_AGENT_BRIDGE_CONFIG = Join-Path $dir 'config.json'
    @{ backend = 'vmware'; vm = (Join-Path $dir 'x.vmx'); guestOS = 'windows'; guestWorkDir = 'C:\w'; credDir = $dir
       profiles = @{ user = @{ username = 'u'; store = 'dpapi'; ref = 'd.cred' } } } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $env:VM_AGENT_BRIDGE_CONFIG -Encoding UTF8
    $w = Join-Path (Join-Path (Join-Path $root 'backends') 'vmware') 'vmrun-guest.ps1'
    $t.Restart()
    $ErrorActionPreference = 'Continue'
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $w raw start gui 2>&1 | Out-String
    $code = $LASTEXITCODE; $took = $t.Elapsed.TotalSeconds
    $note = "$out"
    Remove-Item -LiteralPath (Join-Path $dir 'd.cred')
    $out2 = & $ps -NoProfile -ExecutionPolicy Bypass -File $w raw start gui 2>&1 | Out-String
    Check 'raw start: an error of the wrapper is still shown' ($LASTEXITCODE -eq 1 -and $out2 -match 'd\.cred') "$LASTEXITCODE $out2"
    Check 'raw start: the caller is not held by the window that stays open' ($code -eq 3 -and $out -match 'started' -and $took -lt 20) "$code after $took s: $note"
} finally {
    $env:VMRUN, $env:VM_AGENT_BRIDGE_CONFIG = $old
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { Write-Host "$failed check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
