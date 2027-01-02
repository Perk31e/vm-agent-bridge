# Exit codes of "hyperv-guest.ps1" (mostly "status") with fake Hyper-V commands. No VM, no Hyper-V and no
# elevation is needed: the trap, the functions and the verbs are taken out of the script and run.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$file = Join-Path (Join-Path (Join-Path $root 'backends') 'hyperv') 'hyperv-guest.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
$switch = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.SwitchStatementAst] }, $false)
$parts = @($ast.EndBlock.Traps) + @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] }) + $switch
$code = ($parts | ForEach-Object { $_.Extent.Text }) -join "`r`n"
$ps = (Get-Process -Id $PID).Path
$dir = Join-Path ([IO.Path]::GetTempPath()) ('vab-hyperv-' + [Guid]::NewGuid().ToString('N'))
$script:failed = 0

$fakes = @'
param([string]$Case, [string]$Command)
$ErrorActionPreference = 'Stop'
. '@COMMON@'
Add-Type -TypeDefinition 'public class PSDirectException : System.Exception { public PSDirectException(string m) : base(m) {} }'
$script:polls = 0; $script:logins = 0
function Get-VM([string]$Name) {
    $script:polls++
    $vm = @{ State = 'Running'; Heartbeat = 'OkApplicationsUnknown'; Uptime = [TimeSpan]::FromSeconds(100 + $script:polls) }
    if ($Case -eq 'just-started') { $vm.Uptime = [TimeSpan]::FromSeconds(20 + $script:polls) }
    if ($Case -eq 'off') { $vm.State = 'Off' }
    if ($script:polls -gt 3) {
        if ($Case -eq 'goes-down') { $vm.State = 'Off' }
        if ($Case -eq 'restarts') { $vm.Uptime = [TimeSpan]::FromSeconds(1) }
        if ($Case -eq 'no-heartbeat') { $vm.Heartbeat = 'LostCommunication' }
    }
    [pscustomobject]$vm
}
function Get-VabCredential { if ($Case -eq 'no-file') { throw 'credential file does not exist' } }
function New-PSSession { Invoke-Command }
function Invoke-Command {
    $script:logins++
    if ($script:logins -gt 1 -and $Case -ne 'ok') { Write-Host 'SECOND LOGIN' }
    if ($Case -eq 'ok') { return 'guest\u' }
    if ($Case -eq 'no-answer') { throw (New-Object System.InvalidOperationException 'the guest did not answer') }
    if ($Case -eq 'lost') { throw (New-Object System.Management.Automation.Remoting.PSRemotingTransportException "$([char]0xC5F0)$([char]0xACB0)") }
    throw (New-Object PSDirectException 'The credential is invalid.')
}
function Start-Sleep { }
$Profile = 'admin'; $vmName = 'v'; $cfg = $null; $Rest = @('@COMMON@', 'x')
'@

function Test-Case([string]$Case, [int]$Expected, [string]$Name, [string]$Command = 'status') {
    $ErrorActionPreference = 'Continue'
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $script:child -Case $Case -Command $Command 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($code -eq $Expected -and $out -notmatch 'SECOND LOGIN' -and $out -notmatch '[^\x00-\x7F]') { Write-Host "PASS: $Name" }
    else { Write-Host "FAIL: $Name - exit $code (expected $Expected)`n$out"; $script:failed++ }
}

try {
    New-Item -ItemType Directory -Path $dir | Out-Null
    $script:child = Join-Path $dir 'status.ps1'
    $common = Join-Path (Join-Path $root 'lib') 'common.ps1'
    [IO.File]::WriteAllText($script:child, $fakes.Replace('@COMMON@', $common.Replace("'", "''")) + "`r`n" + $code)
    Test-Case 'ok' 0 '0 when the login works'
    Test-Case 'off' 10 '10 when the VM is off'
    Test-Case 'refused' 11 '11 when the login is refused and the VM stays up'
    Test-Case 'just-started' 13 '13 when the login is refused right after the VM started'
    Test-Case 'goes-down' 13 '13 when the VM goes down after the refusal'
    Test-Case 'restarts' 13 '13 when the VM restarts after the refusal'
    Test-Case 'no-heartbeat' 13 '13 when the heartbeat stops after the refusal'
    Test-Case 'no-answer' 13 '13 when the guest does not answer, although the heartbeat is good'
    Test-Case 'lost' 13 '13 when the connection is lost, without the translated message of Windows'
    Test-Case 'no-file' 1 '1, not 11, when there is no credential file'
    foreach ($verb in 'push', 'pull', 'raw') {
        Test-Case 'refused' 11 "${verb}: 11 after one refused login" $verb
        Test-Case 'just-started' 13 "${verb}: 13 when the login is refused right after the VM started" $verb
        Test-Case 'goes-down' 13 "${verb}: 13 when the VM goes down after the refusal" $verb
        Test-Case 'lost' 13 "${verb}: 13 when the connection is lost" $verb
        Test-Case 'no-file' 1 "${verb}: 1 when there is no credential file" $verb
        Test-Case 'off' 10 "${verb}: 10 when the VM is off" $verb
    }
} finally {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
