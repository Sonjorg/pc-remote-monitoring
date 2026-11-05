$ErrorActionPreference = "Continue"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path

function Stop-OurListener {
    param(
        [int]$Port,
        [string[]]$Names
    )
    $pattern = "^\s*TCP\s+\S+:$Port\s+\S+\s+LISTENING\s+(\d+)\s*$"
    netstat -ano | Select-String -Pattern $pattern | ForEach-Object {
        $procId = [int]$_.Matches[0].Groups[1].Value
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($null -eq $proc) { return }
        if ($Names -contains $proc.ProcessName) {
            Write-Host "Stopper $($proc.ProcessName) (pid $procId)"
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        }
    }
}

New-Item -ItemType Directory -Force -Path (Join-Path $Root "logs") | Out-Null
Set-Content -Path (Join-Path $Root "logs\manual-pause.flag") -Value (Get-Date -Format o) -Encoding ascii

Stop-OurListener -Port 3000 -Names @("grafana-server", "grafana")
Stop-OurListener -Port 9090 -Names @("prometheus")
Stop-OurListener -Port 9835 -Names @("python", "python3", "pythonw")
Stop-OurListener -Port 9182 -Names @("windows_exporter-0.32.0-amd64")
Write-Host "Overvakingen er stoppet."
Start-Sleep -Seconds 2
