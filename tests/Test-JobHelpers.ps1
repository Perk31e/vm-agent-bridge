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
$threw = $false; try { Assert-VabJobScriptName 'job-1.launcher.ps1' } catch { $threw = $true }
Check 'an ordinary script name is accepted' (-not $threw)
$cmd = New-VabLauncherText @{ guestOS = 'windows' } 'C:\w\a.ps1' 'C:\w\a.log'
Check 'Windows launcher: a line break comes before RC=' ($cmd -match 'echo\.>> "C:\\w\\a\.log"\r\necho RC=%vab_rc% >> ')
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
