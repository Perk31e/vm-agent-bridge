[CmdletBinding()]
param(
    [int]$WslTimeoutMs = 30000
)

$ErrorActionPreference = 'Continue'
"observed_at=$(Get-Date -Format o)"
"current_user=$([Environment]::UserName)"
'=== query user ==='
query user 2>&1 | Out-String | Write-Output

$interactive = @(Get-CimInstance Win32_LogonSession -ErrorAction SilentlyContinue |
    Where-Object { $_.LogonType -in @(2, 10) })
"session=$($interactive.Count)"
$interactive | Select-Object LogonId, LogonType, StartTime | Format-Table -AutoSize | Out-String | Write-Output

$explorerOwners = @()
foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue)) {
    $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner -ErrorAction SilentlyContinue
    if ($null -ne $owner -and $owner.ReturnValue -eq 0) {
        $explorerOwners += "$($owner.Domain)\$($owner.User)"
    }
}
if ($explorerOwners.Count -eq 0) {
    'explorer_owner=none'
} else {
    $explorerOwners | Sort-Object -Unique | ForEach-Object { "explorer_owner=$_" }
}

$psi = [Diagnostics.ProcessStartInfo]::new()
$psi.FileName = Join-Path $env:SystemRoot 'System32\wsl.exe'
$psi.Arguments = '-l -v'
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [Text.Encoding]::Unicode
$psi.StandardErrorEncoding = [Text.Encoding]::Unicode
$wsl = [Diagnostics.Process]::Start($psi)
$stdout = $wsl.StandardOutput.ReadToEndAsync()
$stderr = $wsl.StandardError.ReadToEndAsync()
if (-not $wsl.WaitForExit($WslTimeoutMs)) {
    try { $wsl.Kill() } catch [InvalidOperationException] { }
    $wsl.WaitForExit()
    $wslRc = 124
} else {
    $wsl.WaitForExit()
    $wslRc = $wsl.ExitCode
}
"wsl_rc=$wslRc"
'=== wsl stdout ==='
($stdout.Result -replace "`0", '').TrimEnd()
'=== wsl stderr ==='
($stderr.Result -replace "`0", '').TrimEnd()
$wsl.Dispose()

if ($interactive.Count -eq 0) { exit 2 }
if ($wslRc -ne 0) { exit 3 }
exit 0
