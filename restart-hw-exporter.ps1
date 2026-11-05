$ErrorActionPreference = "Continue"
$Root = "C:\Users\sonde\Desktop\systemmonitor"
$result = Join-Path $Root "logs\hw-restart.result"
$lines = New-Object System.Collections.Generic.List[string]

function Add-Line([string]$Message) {
    $lines.Add($Message)
}

try {
    $targets = Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq "python.exe" -and $_.CommandLine -match "hw_exporter"
    }
    foreach ($proc in $targets) {
        taskkill /F /PID $proc.ProcessId | Out-Null
        Add-Line "killed cmd $($proc.ProcessId)"
    }
    foreach ($id in 26068, 91696) {
        $alive = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($alive) {
            taskkill /F /PID $id | Out-Null
            Add-Line "killed id $id"
        }
    }
    Start-Sleep -Seconds 2
    $python = "C:\Python310\python.exe"
    Start-Process -FilePath $python -ArgumentList @((Join-Path $Root "exporter\hw_exporter.py")) `
        -WorkingDirectory $Root -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $Root "logs\hw_exporter.log") `
        -RedirectStandardError (Join-Path $Root "logs\hw_exporter.err.log")
    $seen = $false
    for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Seconds 2
        try {
            $body = (Invoke-WebRequest -Uri "http://127.0.0.1:9835/metrics" -UseBasicParsing -TimeoutSec 4).Content
            $hit = $body -split "`n" | Where-Object { $_ -match "^autopoker_" }
            if ($hit) {
                Add-Line ($hit -join " | ")
                $seen = $true
                break
            }
        } catch {
            Add-Line "scrape $($_.Exception.Message)"
        }
    }
    if (-not $seen) { Add-Line "metric missing" }
} catch {
    Add-Line "fail $($_.Exception.Message)"
}
Set-Content -Path $result -Value ($lines -join "`n") -Encoding utf8
