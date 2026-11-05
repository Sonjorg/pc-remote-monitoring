$ErrorActionPreference = "Stop"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "Ber om administrator for a apne brannmuren for Grafana."
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

$displayName = "PC-overvaking Grafana"
Get-NetFirewallRule -DisplayName $displayName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName $displayName -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3000 -Profile Private -Description "Lokal Grafana for PC-overvaking pa privat nett" | Out-Null
Write-Host "Port 3000 er apen pa private nett. Telefonen kan naa dashboardet nar den er pa samme Wi-Fi."
Start-Sleep -Seconds 4
