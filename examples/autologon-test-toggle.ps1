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
        if (-not $SkipRestoreTask) {
            $task = Test-RestoreTask
            $elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            # Without elevation a task of SYSTEM is not listed, so "False" would be wrong.
            if (-not $task -and -not $elevated) { 'restore_task=unknown (needs elevation)' } else { "restore_task=$task" }
        }
        exit 0
    }

    'Disable' {
        if ((Get-Flag) -ne '1') { 'result=not enabled, nothing to switch off'; exit 2 }
        if (Test-Path -LiteralPath $marker) { 'result=a test is already pending, run Restore first'; exit 3 }

        # Self-contained: the task must not depend on a job script that may be gone later.
        # It cleans up only after the value is verified. If the write fails, the marker and
        # the task both stay, so the task tries again at the next startup.
        $restore = "`$ErrorActionPreference = 'Stop'; " +
            "Set-ItemProperty -Path '$WinlogonPath' -Name AutoAdminLogon -Value '1' -Type String; " +
            "if ((Get-ItemProperty -Path '$WinlogonPath' -Name AutoAdminLogon).AutoAdminLogon -ne '1') { exit 1 }; " +
            "Remove-Item -LiteralPath '$marker' -Force -ErrorAction SilentlyContinue; " +
            "Unregister-ScheduledTask -TaskName '$taskName' -Confirm:`$false -ErrorAction SilentlyContinue; " +
            'exit 0'

        if ($SkipRestoreTask) {
            # Self-test only: expose the command so a test can run it against the scratch key.
            New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
            Set-Content -LiteralPath (Join-Path $StateDir 'restore-command.txt') -Value $restore -Encoding ASCII
        } else {
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($restore))
            try {
                $taskAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
                    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
                $trigger = New-ScheduledTaskTrigger -AtStartup
                $trigger.Delay = "PT${RestoreDelayMinutes}M"
                $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
                # By default a task does not start on battery power, and a guest on a laptop can see one.
                $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
                # These cmdlets do not follow $ErrorActionPreference: without -ErrorAction Stop a
                # refused registration would go on to switch the value off.
                Register-ScheduledTask -TaskName $taskName -Action $taskAction -Trigger $trigger `
                    -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
                if (-not (Test-RestoreTask)) { throw 'the task is missing after registering it' }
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
        "result=switched off; restores itself about $RestoreDelayMinutes min after the next startup (check with Status, the task can start late)"
        exit 0
    }

    'Restore' {
        if (-not (Test-Path -LiteralPath $marker)) { 'result=no test pending, nothing written'; exit 2 }
        $original = ''
        try { $original = [string](Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json).original } catch { $original = '' }
        if ($original -notin @('0', '1')) { 'result=marker unreadable, nothing written'; exit 6 }
        Set-ItemProperty -Path $WinlogonPath -Name AutoAdminLogon -Value $original -Type String
        if ((Get-Flag) -ne $original) { 'result=the write did not take effect, marker and task kept'; exit 7 }
        "auto_admin_logon_now=$(Get-Flag)"
        # Remove the task before the marker: if this fails the test still shows as pending
        # and Restore can simply be run again.
        if (-not $SkipRestoreTask -and (Test-RestoreTask)) {
            try {
                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
            } catch {
                "restore_task=could not be removed: $($_.Exception.Message)"
                'result=value restored, but the restore task is still registered; run Restore again'
                exit 8
            }
        }
        Remove-Item -LiteralPath $marker -Force
        'result=restored; reboot and check the console session before resuming work'
        exit 0
    }
}
