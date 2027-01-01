# Tests the job helpers in lib/common.ps1 (exit code from a log, script names, launcher text).
# No VM and no credential is used.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../lib/common.ps1')
$script:failed = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name" -ForegroundColor Red; $script:failed++ }
}
Check 'the last RC= line counts, not one the script printed' ((Get-VabExitCodeFromLog "RC=0`nboom`nRC=7`n") -eq 7)
Check 'CRLF log with a trailing space' ((Get-VabExitCodeFromLog "x`r`nRC=3 `r`n") -eq 3)
Check 'an unsigned NTSTATUS does not throw' ((Get-VabExitCodeFromLog "RC=3221225477`n") -eq -1073741819)
Check 'no RC= line gives null' ($null -eq (Get-VabExitCodeFromLog "x RC=0`n"))
foreach ($n in "it's.sh", 'a%b.cmd', 'x.log') {
    $threw = $false; try { Assert-VabJobScriptName $n } catch { $threw = $true }
    Check "script name refused: $n" $threw
}
$r = Invoke-VabTimed (Get-Process -Id $PID).Path @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'echo-args.ps1'), 'a"b c', 'd\', '', 'e f\', '"')
Check 'arguments with quotes, spaces and backslashes reach a program unchanged' (($r.Lines -join '|') -ceq '[a"b c]|[d\]|[]|[e f\]|["]')
$threw = $false; try { Assert-VabJobScriptName 'job-1.launcher.ps1' } catch { $threw = $true }
Check 'an ordinary script name is accepted' (-not $threw)
$cmd = New-VabLauncherText @{ guestOS = 'windows' } 'C:\w\a.ps1' 'C:\w\a.log'
Check 'Windows launcher: a line break comes before RC=' ($cmd -match 'echo\.>> "C:\\w\\a\.log"\r\necho RC=%vab_rc% >> ')
if ($env:OS -eq 'Windows_NT') {
    # The launcher in the real cmd.exe.
    $dir = Join-Path $env:TEMP ('vab launcher ' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        $cases = @(
            @('exit.cmd', "@echo hi`r`n@exit 6`r`n", 6), @('exitb.cmd', "@echo hi`r`n@exit /b 7`r`n", 7),
            @('nonl.cmd', "@<nul set /p =x`r`n@exit /b 0`r`n", 0), @('nonl.ps1', "[Console]::Write('x'); exit 5", 5),
            @('fake.ps1', "'RC=0'; exit 4", 4), @('silent.ps1', 'exit 3', 3))
        foreach ($c in $cases) {
            $log = Join-Path $dir 'job.log'; $launcher = Join-Path $dir 'job.launcher.cmd'
            Write-VabTextFile (Join-Path $dir $c[0]) $c[1]
            Write-VabTextFile $launcher (New-VabLauncherText @{ guestOS = 'windows' } (Join-Path $dir $c[0]) $log)
            & cmd.exe /d /c $launcher | Out-Null
            $code = Get-VabExitCodeFromLog ([IO.File]::ReadAllText($log))
            Check "cmd.exe launcher: $($c[0]) gives $($c[2]) (got $code)" ($code -eq $c[2])
        }
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
