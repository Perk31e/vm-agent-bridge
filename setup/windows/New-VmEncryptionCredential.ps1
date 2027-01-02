<#
.SYNOPSIS
    Store a VMware encrypted-image password separately from the guest account.
    RUN THIS YOURSELF, never through an AI agent.

.DESCRIPTION
    Reads the VMware encryption password into a SecureString, stores it with DPAPI in
    the already-protected vm-agent-bridge credential directory, and updates only the
    non-secret vmEncryption reference in config.json. The VMware wrapper then injects
    this credential as -vp into every vmrun call, avoiding an interactive password
    prompt that would otherwise block checkToolsState and guest jobs.

.EXAMPLE
    .\New-VmEncryptionCredential.ps1 -Profile client01
#>
[CmdletBinding()]
param(
    [string]$Profile = 'user',
    [switch]$SkipVerify
)

$ErrorActionPreference = 'Stop'
# One English line for an error that nothing else handles, and exit code 1. PowerShell's own report
# of it is translated by Windows.
trap { Write-Error "$($_.Exception.Message)" -ErrorAction Continue; exit 1 }
. (Join-Path $PSScriptRoot '..\..\lib\common.ps1')
Assert-VabProfileName $Profile

$cfg = Get-VabConfig
if ($cfg.backend -ne 'vmware') { throw "Configured backend is '$($cfg.backend)', not vmware." }
if (-not (Get-Command Get-Credential -ErrorAction SilentlyContinue)) {
    throw 'This setup requires Windows PowerShell / PowerShell with DPAPI support.'
}
$credDir = [IO.Path]::GetFullPath($cfg.credDir)
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$owner = (Get-Acl -LiteralPath $credDir).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
if ($owner -ne $me.User.Value) {
    throw "Credential directory '$credDir' is owned by $owner rather than $($me.Name). If the directory is yours, run this and try again: icacls `"$credDir`" /setowner `"$($me.Name)`""
}

# Same lookup order and host type as backends/vmware/vmrun-guest.ps1, so setup verifies with
# the vmrun the wrapper will use afterwards.
$vmrun = $null
if ($env:VMRUN -and (Test-Path -LiteralPath $env:VMRUN)) { $vmrun = $env:VMRUN }
if (-not $vmrun) {
    $vmrunCommand = Get-Command vmrun -ErrorAction SilentlyContinue
    if ($vmrunCommand) { $vmrun = $vmrunCommand.Source }
}
if (-not $vmrun) {
    $vmrunCandidates = @(
        'C:\Program Files\VMware\VMware Workstation\vmrun.exe',
        'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe',
        'C:\Program Files (x86)\VMware\VMware Player\vmrun.exe'
    )
    $vmrun = $vmrunCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
if (-not $vmrun) { throw 'vmrun.exe not found; cannot verify the VM encryption password. Set $env:VMRUN to its full path.' }
# $IsMacOS only exists on PowerShell 6+; this script runs under Set-StrictMode (lib/common.ps1).
$hostType = if ((Get-Variable -Name IsMacOS -ErrorAction SilentlyContinue) -and $IsMacOS) { 'fusion' } else { 'ws' }
# A VM that is not encrypted opens with any password, so the check below would prove nothing.
# The made-up password keeps vmrun from asking for one itself when the VM is encrypted: on a Mac
# terminal it did, and the right answer typed there looked like "not encrypted".
$open = Invoke-VabTimed $vmrun @('-T', $hostType, '-vp', "vab-made-up-$(Get-Random)", 'listSnapshots', $cfg.vm) 60
if ($open.Code -eq 0) {
    throw "VMware opens this VM with a made-up password, so it is not encrypted: $($cfg.vm). Nothing was asked, stored or changed. This script does not encrypt the VM. Do that first in VMware (VM > Settings > Options > Access Control > Encrypt), or go on without this script."
}

$secure = Read-Host 'Encrypted virtual machine password (not the GUEST password)' -AsSecureString
if ($secure.Length -eq 0) { throw 'Empty password; no credential was stored.' }

# Verify the candidate password with VMware BEFORE overwriting the stored credential.
# `vmrun listSnapshots` authenticates against the encrypted VM and works whether the
# VM is powered off, suspended, or running. (checkToolsState requires the guest to be
# running and is therefore a poor auth probe for setup.)
$candidate = New-Object System.Management.Automation.PSCredential('vmware-encrypted-image', $secure)
$candidatePw = $candidate.GetNetworkCredential().Password
try {
    $probe = Invoke-VabTimed $vmrun @('-T', $hostType, '-vp', $candidatePw, 'listSnapshots', $cfg.vm)
    if ($probe.Code -ne 0) {
        throw "VM encryption password was rejected by VMware; the existing credential was left unchanged. $($probe.Lines -join ' ')"
    }
} finally {
    $candidatePw = $null
}

$securePath = Join-Path $credDir 'vmware-vm-encryption.cred'
if (Test-Path -LiteralPath $securePath) {
    Copy-Item -LiteralPath $securePath -Destination ($securePath + '.bak') -Force
}
$wrapped = New-Object System.Management.Automation.PSCredential('vmware-encrypted-image', $secure)
$wrapped | Export-Clixml -LiteralPath $securePath

# Match New-GuestCredential.ps1: no inherited permissions, only this user and SYSTEM.
$inherit = ''
# Not named $args: that is an automatic variable.
$icaclsArgs = @($securePath, '/inheritance:r', '/grant:r', "*$($me.User.Value):${inherit}F",
                '/grant:r', "*S-1-5-18:${inherit}F", '/q')
$r = Invoke-VabTimed 'icacls.exe' $icaclsArgs
if ($r.Code -ne 0) { throw "icacls failed on '$securePath' (exit $($r.Code))" }
Write-Host "Stored VMware encrypted-image credential in $securePath"

$cfg | Add-Member -NotePropertyName vmEncryption -NotePropertyValue ([pscustomobject]@{
    store = 'dpapi'
    ref = 'vmware-vm-encryption.cred'
}) -Force
$cfg.PSObject.Properties.Remove('_path')
$cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Get-VabConfigPath) -Encoding UTF8
Write-Host "Updated config $(Get-VabConfigPath) (no secrets inside)"
Write-Host 'The VMware wrapper will now supply -vp as well as the guest -gu/-gp credential.'

if ($SkipVerify) { exit 0 }
$wrapper = Join-Path ((Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path) 'backends\vmware\vmrun-guest.ps1'
Write-Host ''
Write-Host "Verifying with: $wrapper raw listSnapshots -Profile $Profile" -ForegroundColor Cyan
& $wrapper raw listSnapshots -Profile $Profile
if ($LASTEXITCODE -ne 0) {
    Write-Warning 'Credential was stored, but verification failed. Check the VM encryption password and VMware state.'
    exit 3
}
Write-Host 'Done. Encrypted-VM and guest credentials are both usable.' -ForegroundColor Green
Write-Host 'NOTE: taking a snapshot of a RUNNING encrypted VM fails with an authentication error.' -ForegroundColor Yellow
Write-Host '      Suspend the VM first (or use a suspend -> snapshot -> start helper).' -ForegroundColor Yellow
