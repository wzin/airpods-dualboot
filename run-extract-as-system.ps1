$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$extractScript = Join-Path $repoRoot "extract-bt-keys.ps1"
$outputFile = Join-Path $repoRoot "bt-keys-output.txt"
$taskName = "AirPodsDualbootExtract"

if (-not (Test-Path $extractScript)) {
    throw "Extractor script not found: $extractScript"
}

if (Test-Path $outputFile) {
    Remove-Item -LiteralPath $outputFile -Force
}

$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -File `"$extractScript`" *> `"$outputFile`""
$triggerTime = (Get-Date).AddMinutes(1)
$trigger = New-ScheduledTaskTrigger -Once -At $triggerTime
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -StartWhenAvailable

try {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
    Start-ScheduledTask -TaskName $taskName

    $deadline = (Get-Date).AddSeconds(45)
    do {
        Start-Sleep -Seconds 2
        if (Test-Path $outputFile) {
            break
        }
    } while ((Get-Date) -lt $deadline)

    if (-not (Test-Path $outputFile)) {
        throw "Timed out waiting for $outputFile"
    }

    Get-Content -LiteralPath $outputFile
}
finally {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
}
