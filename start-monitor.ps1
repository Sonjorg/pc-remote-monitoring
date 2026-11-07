param(
    [switch]$OpenBrowser,
    [switch]$IfDown,
    [switch]$RegisterOnly
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-Line([string]$Message) {
    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "$stamp  $Message"
    Write-Host $line
    Add-Content -Path (Join-Path $Root "logs\start.log") -Value $line -Encoding utf8
}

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
            Write-Line "Stopper $($proc.ProcessName) (pid $procId) pa port $Port"
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        }
    }
}

function Wait-Http {
    param(
        [string]$Url,
        [int]$Attempts = 90
    )
    for ($i = 0; $i -lt $Attempts; $i++) {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
            if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 500) {
                return $true
            }
        } catch {
            Start-Sleep -Seconds 1
        }
    }
    return $false
}

function Test-TcpPortExcluded {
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

function Register-BootTasks {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        $existing = Get-ScheduledTask -TaskName "PC-overvaking" -ErrorAction SilentlyContinue
        $atBoot = $false
        if ($existing) {
            $atBoot = @($existing.Triggers | Where-Object { $_.CimClass.CimClassName -eq "MSFT_TaskBootTrigger" }).Count -gt 0
        }
        if ($existing -and $existing.Principal.UserId -match "SYSTEM" -and $atBoot) {
            return
        }
        Write-Line "Autostart uten innlogging krever administrator."
        return
    }

    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $startSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    $arg = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Root\start-monitor.ps1`""
    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg -WorkingDirectory $Root
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = "PT30S"
    Register-ScheduledTask -TaskName "PC-overvaking" -Action $action -Trigger $trigger -Settings $startSettings -Principal $principal -Force | Out-Null
    Write-Line "Autostart ved oppstart er registrert. Dashboardet kjorer uten innlogging."

    $checkArg = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Root\start-monitor.ps1`" -IfDown"
    $checkAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $checkArg -WorkingDirectory $Root
    $checkSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    $checkBoot = New-ScheduledTaskTrigger -AtStartup
    $checkBoot.Delay = "PT2M"
    $checkRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    Register-ScheduledTask -TaskName "PC-overvaking-sjekk" -Action $checkAction -Trigger @($checkBoot, $checkRepeat) -Settings $checkSettings -Principal $principal -Force | Out-Null
    Write-Line "Sjekk hvert 5. minutt er registrert"
}

function Get-LanIp {
    try {
        $route = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
            Where-Object { $_.NextHop -and $_.NextHop -ne "0.0.0.0" } |
            Sort-Object RouteMetric, InterfaceMetric |
            Select-Object -First 1
        if ($null -eq $route) { return $null }
        $addr = Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notlike "169.254*" -and $_.IPAddress -ne "127.0.0.1" } |
            Select-Object -First 1
        return $addr.IPAddress
    } catch {
        return $null
    }
}

if ($RegisterOnly) {
    Register-BootTasks
    Start-ScheduledTask -TaskName "PC-overvaking"
    exit 0
}

$pauseFlag = Join-Path $Root "logs\manual-pause.flag"
if ($IfDown) {
    if (Test-Path $pauseFlag) { exit 0 }
    if (Wait-Http -Url "http://127.0.0.1:3000/api/health" -Attempts 2) { exit 0 }
    if (Test-TcpPortExcluded -Port 3000) {
        Write-Line "Port 3000 er reservert av Windows. Grafana blir ikke startet pa nytt for porten er frigjort."
        exit 1
    }
} elseif (Test-Path $pauseFlag) {
    Remove-Item $pauseFlag -Force -ErrorAction SilentlyContinue
}

New-Item -ItemType Directory -Force -Path @(
    (Join-Path $Root "logs"),
    (Join-Path $Root "data\prometheus"),
    (Join-Path $Root "data\grafana\plugins")
) | Out-Null

$script:lockStream = $null
try {
    $script:lockStream = [System.IO.File]::Open(
        (Join-Path $Root "logs\start.lock"),
        [System.IO.FileMode]::OpenOrCreate,
        [System.IO.FileAccess]::ReadWrite,
        [System.IO.FileShare]::None)
} catch {
    Write-Line "En annen oppstart kjorer allerede"
    exit 0
}

$prom = Get-ChildItem -Path (Join-Path $Root "bin") -Recurse -Filter prometheus.exe | Select-Object -First 1
$graf = Get-ChildItem -Path (Join-Path $Root "bin") -Recurse -Filter grafana.exe | Select-Object -First 1
$win = Get-ChildItem -Path $Root -Filter "windows_exporter*.exe" | Select-Object -First 1
$python = @(
    "C:\Python310\python.exe",
    "C:\Python311\python.exe",
    "C:\Python312\python.exe",
    "C:\Python313\python.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $python) {
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and $cmd.Source -notlike "*WindowsApps*") { $python = $cmd.Source }
}

if (-not $prom) { throw "Fant ikke prometheus.exe. Pakk ut bin\prometheus.zip forst." }
if (-not $graf) { throw "Fant ikke grafana.exe. Pakk ut Grafana forst." }
if (-not $win) { throw "Fant ikke windows_exporter." }
if (-not $python -or -not (Test-Path $python)) { throw "Fant ikke Python." }

Write-Line "Starter PC-overvaking"
Stop-OurListener -Port 9182 -Names @("windows_exporter-0.32.0-amd64")
Stop-OurListener -Port 9835 -Names @("python", "python3", "pythonw")
Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like "*hw_exporter.py*" } |
    ForEach-Object {
        Write-Line "Stopper python hw_exporter (pid $($_.ProcessId))"
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
Stop-OurListener -Port 9090 -Names @("prometheus")
Stop-OurListener -Port 3000 -Names @("grafana-server", "grafana")
Start-Sleep -Seconds 1

$winArgs = @(
    "--web.listen-address=127.0.0.1:9182",
    "--collectors.enabled=cpu,memory,logical_disk,net,os,system",
    "--collector.logical_disk.volume-include=C:|D:|G:",
    "--log.level=info",
    "--log.file=$Root\logs\windows_exporter.log"
)
Start-Process -FilePath $win.FullName -ArgumentList $winArgs -WorkingDirectory $Root -WindowStyle Hidden | Out-Null

$pyArgs = @((Join-Path $Root "exporter\hw_exporter.py"))
Start-Process -FilePath $python -ArgumentList $pyArgs -WorkingDirectory $Root -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $Root "logs\hw_exporter.log") `
    -RedirectStandardError (Join-Path $Root "logs\hw_exporter.err.log") | Out-Null

$promArgs = @(
    "--config.file=$Root\config\prometheus.yml",
    "--storage.tsdb.path=$Root\data\prometheus",
    "--storage.tsdb.retention.time=40d",
    "--storage.tsdb.retention.size=2GB",
    "--web.listen-address=127.0.0.1:9090"
)
Start-Process -FilePath $prom.FullName -ArgumentList $promArgs -WorkingDirectory $prom.DirectoryName -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $Root "logs\prometheus.log") `
    -RedirectStandardError (Join-Path $Root "logs\prometheus.err.log") | Out-Null

$grafHome = Split-Path $graf.DirectoryName -Parent
$grafArgs = @(
    "server",
    "--homepath=$grafHome",
    "--config=$Root\config\grafana\grafana.ini"
)
$portBlocked = Test-TcpPortExcluded -Port 3000
if ($portBlocked) {
    Write-Line "Windows har reservert port 3000, sa Grafana kan ikke starte."
    Write-Line "Kjor fix-grafana-port.ps1 som administrator, og start overvakingen pa nytt."
} else {
    Start-Process -FilePath $graf.FullName -ArgumentList $grafArgs -WorkingDirectory $grafHome -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $Root "logs\grafana-stdout.log") `
        -RedirectStandardError (Join-Path $Root "logs\grafana-stderr.log") | Out-Null
}

Write-Line "Venter pa Prometheus og Grafana"
$promReady = Wait-Http "http://127.0.0.1:9090/-/ready"
if ($portBlocked) {
    $grafReady = $false
} else {
    $grafReady = Wait-Http "http://127.0.0.1:3000/api/health"
}
if (-not $promReady) { Write-Line "Prometheus svarte ikke. Se logs\prometheus.err.log" }
if (-not $grafReady) { Write-Line "Grafana svarte ikke. Se logs\grafana-stderr.log" }

if ($grafReady) {
    try {
        $pair = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("admin:admin"))
        Invoke-RestMethod -Method Put -Uri "http://127.0.0.1:3000/api/org/preferences" `
            -Headers @{ Authorization = "Basic $pair" } `
            -ContentType "application/json" `
            -Body '{"homeDashboardUID":"pc-oversikt","theme":"dark"}' | Out-Null
        Write-Line "Dashboard er satt som startside"
    } catch {
        Write-Line "Kunne ikke sette startside: $($_.Exception.Message)"
    }
}

try {
    Register-BootTasks
} catch {
    Write-Line "Autostart ble ikke registrert: $($_.Exception.Message)"
}

$lan = Get-LanIp
$localUrl = "http://127.0.0.1:3000/d/pc-oversikt"
Write-Host ""
Write-Host "Dashboard pa denne PC-en:"
Write-Host "  $localUrl"
if ($lan) {
    Write-Host "Fra telefon eller annen PC pa samme Wi-Fi:"
    Write-Host "  http://${lan}:3000/d/pc-oversikt"
} else {
    Write-Host "Fant ikke LAN-adresse. Bruk IP-adressen til Wi-Fi-kortet, port 3000."
}
Write-Host ""
Write-Host "Visning krever ikke innlogging. Redigering: admin / admin"
Write-Host "Ikke apne port 3000 mot internett. Bruk Tailscale hvis du vil se dashboardet borte fra hjemmenettet."

$fw = Get-NetFirewallRule -DisplayName "PC-overvaking Grafana" -ErrorAction SilentlyContinue
if (-not $fw) {
    Write-Host ""
    Write-Host "Telefonen kommer ikke inn for brannmuren er apnet."
    Write-Host "Hoyreklikk open-firewall.cmd og velg Kjor som administrator."
}

if ($script:lockStream) {
    $script:lockStream.Dispose()
    $script:lockStream = $null
}

if ($OpenBrowser -and $grafReady) {
    Start-Process $localUrl
    Write-Host ""
    Write-Host "Trykk en tast for a lukke vinduet. Overvakingen fortsetter i bakgrunnen."
    try { $null = [Console]::ReadKey($true) } catch { }
}

if (-not $promReady -or -not $grafReady) { exit 1 }
