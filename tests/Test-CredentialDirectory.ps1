# The credential directory check in New-GuestCredential.ps1. Only its two path functions are
# loaded and no folder is created; the script itself asks for a password and is not run.
$ErrorActionPreference = 'Stop'
$file = Join-Path $PSScriptRoot '../setup/windows/New-GuestCredential.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file).Path, [ref]$null, [ref]$null)
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($f.Name -in 'Test-UnderPath', 'Get-CredDirProblems') { . ([scriptblock]::Create($f.Extent.Text)) }
}
$repoRoot = 'C:\none\repo'
$oldLocal = $env:LOCALAPPDATA
$script:cwd = ''
$script:failed = 0
# The paths are made up, so the drive need not exist.
function Join-Path([string]$a, [string]$b) { "$a\$b" }
function Get-Location { [pscustomobject]@{ Path = $script:cwd } }

function Test-Case([string]$Name, [string]$Cwd, [string]$Dir, [bool]$Refused) {
    $script:cwd = $Cwd
    $hit = @(Get-CredDirProblems $Dir | Where-Object { $_ -match 'current working directory' }).Count -gt 0
    if ($hit -eq $Refused) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name"; $script:failed++ }
}

try {
    $env:LOCALAPPDATA = 'C:\none\home\AppData\Local'
    Test-Case 'the recommended folder is accepted from the home folder' 'C:\none\home' 'C:\none\home\AppData\Local\vm-agent-bridge\creds' $false
    Test-Case 'a folder inside the current project is refused' 'C:\none\home\project' 'C:\none\home\project\creds' $true
    Test-Case 'a folder outside the current project is accepted' 'C:\none\home\project' 'C:\none\secure' $false
} finally { $env:LOCALAPPDATA = $oldLocal }
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
