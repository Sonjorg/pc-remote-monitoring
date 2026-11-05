$ErrorActionPreference = "Stop"
$log = "C:\Users\sonde\Desktop\systemmonitor\logs\tailscale-install.log"
New-Item -ItemType Directory -Force -Path "C:\Users\sonde\Desktop\systemmonitor\logs" | Out-Null

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

function Log([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $Message"
    Add-Content -Path $log -Value $line -Encoding utf8
}

try {
    $msi = "C:\Users\sonde\Desktop\systemmonitor\bin\tailscale-setup-1.104.4-amd64.msi"
    Log "Installing $msi"
    $proc = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/i", $msi, "/qn", "/norestart", "TS_NOLAUNCH=1") -Wait -PassThru
    Log "msiexec exit $($proc.ExitCode)"
    if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 3010) {
        throw "msiexec failed with exit $($proc.ExitCode)"
    }

    $ruleName = "PC-overvaking Grafana Tailscale"
    Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3000 -RemoteAddress 100.64.0.0/10 -Profile Any -Description "Grafana fra Tailscale-nettet" | Out-Null
    Log "Firewall rule added"
    Set-Content -Path "C:\Users\sonde\Desktop\systemmonitor\logs\tailscale-install.ok" -Value "ok" -Encoding ascii
} catch {
    Log "ERROR $($_.Exception.Message)"
    Set-Content -Path "C:\Users\sonde\Desktop\systemmonitor\logs\tailscale-install.ok" -Value "error" -Encoding ascii
    exit 1
}
