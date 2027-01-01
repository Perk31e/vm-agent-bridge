# The credential directory check and the known user name in New-GuestCredential.ps1. Only these
# functions are loaded; the script itself asks for a password and is not run.
$ErrorActionPreference = 'Stop'
$file = Join-Path $PSScriptRoot '../setup/windows/New-GuestCredential.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file).Path, [ref]$null, [ref]$null)
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($f.Name -in 'Test-UnderPath', 'Get-CredDirProblems', 'Get-KnownUserName', 'Reset-ForeignSettings') { . ([scriptblock]::Create($f.Extent.Text)) }
}
$config = Join-Path ([IO.Path]::GetTempPath()) ('vab-setup-' + [Guid]::NewGuid().ToString('N') + '.json')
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

function Test-Name([string]$Name, [string]$Vm, [string]$Profile, [string]$Expected) {
    $got = Get-KnownUserName $config $Vm $Profile
    if ($got -ceq $Expected) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name - got '$got'"; $script:failed++ }
}

try {
    Set-StrictMode -Version 2.0   # as in the script
    Test-Name 'no user name without a config' 'v' 'user' ''
    [IO.File]::WriteAllText($config, '{"vm":"v","profiles":{"user":{"username":"bob"}}}')
    Test-Name 'the stored user name is offered again' 'v' 'user' 'bob'
    # A config saved by an editor as UTF-8 without BOM; PowerShell 5.1 would read it as ANSI.
    $korean = "$([char]0xD55C)$([char]0xAE00)"
    [IO.File]::WriteAllText($config, "{`"vm`":`"$korean`",`"profiles`":{`"user`":{`"username`":`"$korean`"}}}")
    Test-Name 'Korean text in a config without BOM' $korean 'user' $korean
    [IO.File]::WriteAllText($config, '{"vm":"v","profiles":{"user":{"username":"bob"}}}')
    Test-Name 'no user name for another VM' 'other' 'user' ''
    Test-Name 'no user name for a new profile' 'v' 'admin' ''
    function Test-Reset([string]$Name, [string]$Vm, [string]$Os, [string]$Expected) {
        $c = '{"vm":"v","guestOS":"windows","guestWorkDir":"w","vmEncryption":{"ref":"r"}}' | ConvertFrom-Json
        Reset-ForeignSettings $c $Vm $Os | Out-Null
        $got = @($c.PSObject.Properties.Name) -join ','
        if ($got -ceq $Expected) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name - $got"; $script:failed++ }
    }
    Test-Reset 'the same VM keeps its image password' 'v' 'windows' 'vm,guestOS,guestWorkDir,vmEncryption'
    Test-Reset 'another VM does not get the image password' 'other' 'windows' 'vm,guestOS,guestWorkDir'
    Test-Reset 'another guest OS does not get the work folder' 'v' 'linux' 'vm,guestOS,vmEncryption'
    $env:LOCALAPPDATA = 'C:\none\home\AppData\Local'
    Test-Case 'the recommended folder is accepted from the home folder' 'C:\none\home' 'C:\none\home\AppData\Local\vm-agent-bridge\creds' $false
    Test-Case 'a folder inside the current project is refused' 'C:\none\home\project' 'C:\none\home\project\creds' $true
    Test-Case 'a folder outside the current project is accepted' 'C:\none\home\project' 'C:\none\secure' $false
} finally { $env:LOCALAPPDATA = $oldLocal; if (Test-Path -LiteralPath $config) { Remove-Item -LiteralPath $config } }
if ($script:failed) { Write-Host "$($script:failed) check(s) failed"; exit 1 }
Write-Host 'All checks passed.'
