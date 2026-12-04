# Static contract test; never runs WSL or a credential path on the host.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..'
$example = Join-Path $root 'examples\check-interactive-session.ps1'
$errors = @()
[void][System.Management.Automation.Language.Parser]::ParseFile($example, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }

$text = [IO.File]::ReadAllText($example)
foreach ($token in @('session=', 'explorer_owner=', 'wsl_rc=', 'exit 2', 'exit 3')) {
    if (-not $text.Contains($token)) { throw "Missing probe contract token: $token" }
}
foreach ($pattern in @('-gp', '-vp', 'Get-Credential', 'Import-Clixml', 'DefaultPassword', 'credDir', 'GetNetworkCredential', 'vmrun')) {
    if ($text.IndexOf($pattern, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "Credential/hypervisor path leaked into the example: $pattern"
    }
}
Write-Host 'PASS: interactive-session example syntax, output contract and credential boundary.'
