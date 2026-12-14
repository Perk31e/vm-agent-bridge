# Switch AutoAdminLogon off for ONE boot-without-logon test and get it back safely.
# Run through `job -Profile admin`, and only after the user approved it for this VM.
#
#   -Action Status   read-only: current value, pending test, restore task
#   -Action Disable  registers a self-removing restore task FIRST, then writes 0
#   -Action Restore  writes the recorded original value back and removes the task
#
# The restore task runs at startup after a delay, as SYSTEM. So the next boot has no
# automatic logon (the test), and every boot after that has it again even if nobody
# ever calls Restore. If the task cannot be registered, nothing is changed.
# This script never reads or writes a password or an LSA secret.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('Status', 'Disable', 'Restore')][string]$Action,
    [ValidateRange(1, 60)][int]$RestoreDelayMinutes = 3,
    [string]$WinlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon',
    [string]$StateDir = (Join-Path $env:ProgramData 'vm-agent-bridge'),
    [switch]$SkipRestoreTask
)

$ErrorActionPreference = 'Stop'
$realPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$taskName = 'VabRestoreAutoAdminLogon'
$marker = Join-Path $StateDir 'autologon-test.json'

if ($SkipRestoreTask -and $WinlogonPath -eq $realPath) {
    'refused=SkipRestoreTask is for self-tests against a scratch key only'
    exit 5
}

function Get-Flag {
    $item = Get-ItemProperty -Path $WinlogonPath -Name AutoAdminLogon -ErrorAction SilentlyContinue
    if ($null -eq $item) { return '' }
    return [string]$item.AutoAdminLogon
}

function Test-RestoreTask {
    return ($null -ne (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue))
}

"observed_at=$(Get-Date -Format o)"
"action=$Action"
"auto_admin_logon=$(Get-Flag)"
"test_pending=$(Test-Path -LiteralPath $marker)"

switch ($Action) {
    'Status' {
        if (-not $SkipRestoreTask) { "restore_task=$(Test-RestoreTask)" }
        exit 0
    }

    'Disable' {
        if ((Get-Flag) -ne '1') { 'result=not enabled, nothing to switch off'; exit 2 }
        if (Test-Path -LiteralPath $marker) { 'result=a test is already pending, run Restore first'; exit 3 }

        if (-not $SkipRestoreTask) {
            # Self-contained: the task must not depend on a job script that may be gone later.
            $restore = "Set-ItemProperty -Path '$WinlogonPath' -Name AutoAdminLogon -Value '1' -Type String; " +
                "Remove-Item -LiteralPath '$marker' -Force -ErrorAction SilentlyContinue; " +
                "Unregister-ScheduledTask -TaskName '$taskName' -Confirm:`$false"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($restore))
            try {
                $taskAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
                    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
                $trigger = New-ScheduledTaskTrigger -AtStartup
                $trigger.Delay = "PT${RestoreDelayMinutes}M"
                $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
                Register-ScheduledTask -TaskName $taskName -Action $taskAction -Trigger $trigger `
                    -Principal $principal -Force | Out-Null
            } catch {
                "restore_task=failed: $($_.Exception.Message)"
                'result=unchanged, the restore task could not be registered (admin rights needed)'
                exit 4
            }
            'restore_task=True'
        }

        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
        @{ original = '1'; disabled_at = (Get-Date -Format o) } | ConvertTo-Json |
            Set-Content -LiteralPath $marker -Encoding ASCII
        Set-ItemProperty -Path $WinlogonPath -Name AutoAdminLogon -Value '0' -Type String
        "auto_admin_logon_now=$(Get-Flag)"
        "result=switched off; restores itself $RestoreDelayMinutes min after the next startup"
        exit 0
    }

    'Restore' {
        if (-not (Test-Path -LiteralPath $marker)) { 'result=no test pending, nothing written'; exit 2 }
        $original = [string](Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json).original
        if ($original -notin @('0', '1')) { 'result=marker unreadable, nothing written'; exit 6 }
        Set-ItemProperty -Path $WinlogonPath -Name AutoAdminLogon -Value $original -Type String
        Remove-Item -LiteralPath $marker -Force
        if (-not $SkipRestoreTask -and (Test-RestoreTask)) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        }
        "auto_admin_logon_now=$(Get-Flag)"
        'result=restored; reboot and check the console session before resuming work'
        exit 0
    }
}
