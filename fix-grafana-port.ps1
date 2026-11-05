$ErrorActionPreference = "Continue"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $Root "logs\fix-grafana-port.log"
New-Item -ItemType Directory -Force -Path (Join-Path $Root "logs") | Out-Null

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

function Log([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
    Add-Content -Path $log -Value $line -Encoding utf8
    Write-Host $line
}

function Test-PortBlocked {
    param([int]$Port)
    $lines = netsh interface ipv4 show excludedportrange protocol=tcp
    foreach ($line in $lines) {
        if ($line -match '^\s*(\d+)\s+(\d+)') {
            $start = [int]$Matches[1]
            $end = [int]$Matches[2]
            if ($Port -ge $start -and $Port -le $end) { return $true }
        }
    }
    return $false
}

Remove-Item $log -ErrorAction SilentlyContinue
Log "Frigjor port 3000"

$ipv4 = netsh int ipv4 set dynamicport tcp start=49152 num=16384 | Out-String
Log ("ipv4 dynamicport: " + $ipv4.Trim())
$ipv6 = netsh int ipv6 set dynamicport tcp start=49152 num=16384 | Out-String
Log ("ipv6 dynamicport: " + $ipv6.Trim())

foreach ($name in @("hns", "winnat")) {
    try {
        Stop-Service -Name $name -Force -ErrorAction Stop
        Log "Stoppet $name"
    } catch {
        Log "Kunne ikke stoppe ${name}: $($_.Exception.Message)"
    }
}

Start-Sleep -Seconds 2
$whileStopped = Test-PortBlocked -Port 3000
Log ("Port 3000 reservert mens tjenestene er stoppet: $whileStopped")

foreach ($name in @("winnat", "hns")) {
    try {
        Start-Service -Name $name -ErrorAction Stop
        Log "Startet $name"
    } catch {
        Log "Kunne ikke starte ${name}: $($_.Exception.Message)"
    }
}

Start-Sleep -Seconds 2
$blocked = Test-PortBlocked -Port 3000
$excluded = netsh interface ipv4 show excludedportrange protocol=tcp | Out-String
Log "Utelatte porter etter omstart:"
Add-Content -Path $log -Value $excluded -Encoding utf8
$dynamic = netsh int ipv4 show dynamicport tcp | Out-String
Log $dynamic.Trim()

if ($blocked) {
    Log "Port 3000 er fortsatt reservert. Start PC-en pa nytt, sa gjelder det nye portomradet."
    Set-Content -Path (Join-Path $Root "logs\fix-grafana-port.ok") -Value "still-blocked" -Encoding ascii
    exit 2
}

Log "Port 3000 er ledig"
Set-Content -Path (Join-Path $Root "logs\fix-grafana-port.ok") -Value "free" -Encoding ascii
exit 0
