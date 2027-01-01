# The wrappers and setup scripts must speak English on a Windows with another display language.
# Starts them with wrong input, in processes whose UI language is Korean, and looks for any letter
# outside ASCII. Without the Korean language files Windows answers in English anyway; then only the
# exit codes and the texts are checked. No VM and no real credential is used.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$exe = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('vab-english-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$env:VM_AGENT_BRIDGE_CONFIG = Join-Path $tmp 'config.json'
$script:failed = 0

function Test-Script([string]$Name, [string]$Script, [string]$Arguments, [string]$Expected) {
    $path = Join-Path $root $Script
    $command = "try { [Threading.Thread]::CurrentThread.CurrentUICulture = 'ko-KR' } catch { }; & '$path' $Arguments; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $ErrorActionPreference = 'Continue'
    $out = (& $exe -NoProfile -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $encoded 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    # The error text may be wrapped at the console width.
    $flat = $out -replace '\s+', ''
    $ok = $code -eq 1 -and $flat.Contains(($Expected -replace '\s+', '')) -and $out -notmatch '[^\x00-\x7F]'
    Write-Host "$(if ($ok) { 'PASS' } else { 'FAIL' }): $Name"
    if (-not $ok) { Write-Host "      exit $code`n$out"; $script:failed++ }
}

try {
    foreach ($w in 'backends/vmware/vmrun-guest.ps1', 'backends/virtualbox/vbox-guest.ps1') {
        Test-Script "$w, unknown verb" $w 'zzz' "Unknown command 'zzz'. Use one of: status"
        Test-Script "$w, no verb" $w '' "Unknown command ''. Use one of: status"
        Test-Script "$w, no config" $w 'status' 'vm-agent-bridge config not found'
    }
    [IO.File]::WriteAllText($env:VM_AGENT_BRIDGE_CONFIG, '{"backend":"vmware","vm":"x","credDir":"C:\\none","profiles":{"user":{"username":"u","store":"dpapi","ref":"none.cred"}}}')
    $env:VMRUN = $exe; $env:VBOXMANAGE = $exe
    Test-Script 'push of a file that does not exist' 'backends/vmware/vmrun-guest.ps1' 'push C:\no-such-file C:\x' 'no-such-file'
    Test-Script 'push without arguments' 'backends/vmware/vmrun-guest.ps1' 'push' 'usage: push <hostPath> <guestPath>'
    Test-Script 'setup, wrong backend' 'setup/windows/New-GuestCredential.ps1' '-Backend zzz -Vm x' "Unknown -Backend 'zzz'"
    Test-Script 'setup, no VM' 'setup/windows/New-GuestCredential.ps1' '-Backend vmware' 'Missing -Vm'
    Test-Script 'setup, wrong profile name' 'setup/windows/New-GuestCredential.ps1' "-Backend vmware -Vm x -Profile 'a b'" 'Invalid profile name'
    Test-Script 'image password setup, wrong profile name' 'setup/windows/New-VmEncryptionCredential.ps1' "-Profile 'a b'" 'Invalid profile name'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
exit 0
