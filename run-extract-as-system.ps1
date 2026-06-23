<#
.SYNOPSIS
    Run extract-bt-keys.ps1 as the SYSTEM account without PsExec.

.DESCRIPTION
    The BLE/BR-EDR pairing keys live under an ACL-protected registry path that
    only the SYSTEM account can read. This helper registers a one-shot Scheduled
    Task that runs the extractor as SYSTEM, waits for it to finish, and prints
    the captured output (also written to bt-keys-output.txt).

.NOTES
    PowerShell blocks script execution by default, so this file cannot fix its
    OWN launch policy. Launch it with an explicit bypass from an elevated
    PowerShell / cmd:

        powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run-extract-as-system.ps1

    or set the policy for the current session first:

        Set-ExecutionPolicy -Scope Process Bypass -Force
        .\run-extract-as-system.ps1
#>

[CmdletBinding()]
param(
    # Leave the Scheduled Task registered after running (useful for inspecting
    # its History in Task Scheduler when debugging).
    [switch]$KeepTask
)

$ErrorActionPreference = "Stop"

$repoRoot      = Split-Path -Parent $MyInvocation.MyCommand.Path
$extractScript = Join-Path $repoRoot "extract-bt-keys.ps1"
$outputFile    = Join-Path $repoRoot "bt-keys-output.txt"
$taskName      = "AirPodsDualbootExtract"

Remove-Item -LiteralPath $outputFile -Force -ErrorAction SilentlyContinue

if (-not (Test-Path $extractScript)) {
    throw "Extractor script not found: $extractScript"
}

# Run the extractor under -Command (not -File) so we can redirect every stream
# (including errors) into the output file from inside the SYSTEM context.
$cmd = "& '$extractScript' *> '$outputFile'"

$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -Command $cmd" `
    -WorkingDirectory $repoRoot

$trigger   = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1)
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -StartWhenAvailable

Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

Register-ScheduledTask `
    -TaskName $taskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings | Out-Null

Start-ScheduledTask -TaskName $taskName

# Wait until the output file appears or the task has finished running.
$deadline = (Get-Date).AddSeconds(90)
do {
    Start-Sleep -Seconds 2
    if (Test-Path $outputFile) { break }

    $info = Get-ScheduledTaskInfo -TaskName $taskName
    $task = Get-ScheduledTask     -TaskName $taskName
    if ($task.State -ne "Running" -and $info.LastRunTime.Year -gt 1999) { break }
} while ((Get-Date) -lt $deadline)

$info = Get-ScheduledTaskInfo -TaskName $taskName
Write-Host "Task LastTaskResult: $($info.LastTaskResult)"

if (Test-Path $outputFile) {
    Get-Content -LiteralPath $outputFile
} else {
    Write-Host "No output file was created." -ForegroundColor Yellow
    Write-Host "Open Task Scheduler > $taskName > History for details, or re-run with -KeepTask."
}

if (-not $KeepTask) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
}
