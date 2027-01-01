# Runs every tests/Test-*.ps1 in a process of its own, with the PowerShell that runs this file.
# No VM and no real credential is used. Exits 1 when a test fails.
$exe = (Get-Process -Id $PID).Path
Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$failed = @()
foreach ($t in Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'Test-*.ps1' | Sort-Object Name) {
    Write-Host "== $($t.Name)"
    & $exe -NoProfile -ExecutionPolicy Bypass -File $t.FullName
    if ($LASTEXITCODE -ne 0) { $failed += $t.Name }
}
if ($failed.Count) { Write-Host "FAILED: $($failed -join ', ')"; exit 1 }
Write-Host 'All test files passed.'
exit 0
