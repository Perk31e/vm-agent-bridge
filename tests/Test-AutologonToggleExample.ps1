# Contract and logic test for examples/autologon-test-toggle.ps1.
# Uses a scratch HKCU key and a temp folder; never touches Winlogon, a scheduled task,
# a credential or a VM.
$ErrorActionPreference = 'Stop'
$example = Join-Path $PSScriptRoot '..\examples\autologon-test-toggle.ps1'
$errors = @()
[void][System.Management.Automation.Language.Parser]::ParseFile($example, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }

$text = [IO.File]::ReadAllText($example)
foreach ($pattern in @('DefaultPassword', '-gp', '-vp', 'Get-Credential', 'Import-Clixml',
        'GetNetworkCredential', 'vmrun', 'Autologon.exe', 'LsaStorePrivateData', 'LsaRetrievePrivateData')) {
    if ($text.IndexOf($pattern, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "Credential path leaked into the example: $pattern"
    }
}
# The restore task has to be registered before the value is written.
if ($text.IndexOf('Register-ScheduledTask') -gt $text.IndexOf("-Value '0'")) {
    throw 'The flag is written before the restore task is registered.'
}
Write-Host 'PASS: syntax, credential boundary and restore-task-first order.'

$key = "HKCU:\Software\vm-agent-bridge-selftest-$([guid]::NewGuid().ToString('N'))"
$state = Join-Path ([IO.Path]::GetTempPath()) "vab-selftest-$([guid]::NewGuid().ToString('N'))"
function Invoke-Toggle([string]$Action, [switch]$RealPath) {
    $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $example, '-Action', $Action, '-SkipRestoreTask')
    if (-not $RealPath) { $psArgs += @('-WinlogonPath', $key, '-StateDir', $state) }
    $null = & powershell @psArgs
    return $LASTEXITCODE
}
function Get-Value { (Get-ItemProperty -Path $key -Name AutoAdminLogon).AutoAdminLogon }
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw "FAIL: $Message" } }

try {
    New-Item -Path $key -Force | Out-Null
    Set-ItemProperty -Path $key -Name AutoAdminLogon -Value '1' -Type String

    Assert ((Invoke-Toggle Status) -eq 0) 'Status exits 0'
    Assert ((Get-Value) -eq '1') 'Status writes nothing'
    Assert ((Invoke-Toggle Restore) -eq 2) 'Restore without a pending test exits 2'
    Assert ((Get-Value) -eq '1') 'Restore without a pending test writes nothing'

    Assert ((Invoke-Toggle Disable) -eq 0) 'Disable exits 0'
    Assert ((Get-Value) -eq '0') 'Disable writes 0'
    Assert (Test-Path (Join-Path $state 'autologon-test.json')) 'Disable records the original value'
    Assert ((Invoke-Toggle Disable) -eq 2) 'Disable on a value that is already 0 exits 2'

    Set-ItemProperty -Path $key -Name AutoAdminLogon -Value '1' -Type String
    Assert ((Invoke-Toggle Disable) -eq 3) 'Disable with a pending test exits 3'
    Assert ((Get-Value) -eq '1') 'Disable with a pending test writes nothing'
    Set-ItemProperty -Path $key -Name AutoAdminLogon -Value '0' -Type String

    Assert ((Invoke-Toggle Restore) -eq 0) 'Restore exits 0'
    Assert ((Get-Value) -eq '1') 'Restore writes the recorded value back'
    Assert (-not (Test-Path (Join-Path $state 'autologon-test.json'))) 'Restore removes the marker'

    Assert ((Invoke-Toggle Disable -RealPath) -eq 5) 'SkipRestoreTask is refused for the real Winlogon key'
    Write-Host 'PASS: status, disable, restore and refusal logic against a scratch key.'
} finally {
    Remove-Item -Path $key -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $state -Recurse -Force -ErrorAction SilentlyContinue
}
