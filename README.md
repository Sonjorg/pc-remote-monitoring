# PC-overvaking

Grafana-dashboard for denne PC-en (Intel Core Ultra 7 270K Plus, 32 GB RAM, GeForce RTX 2080 Ti).

## Åpne dashboardet

På denne PC-en:

`http://127.0.0.1:3000/d/pc-oversikt`

Fra telefon eller en annen PC på samme Wi-Fi:

`http://192.168.10.171:3000/d/pc-oversikt`

IP-adressen kan endre seg. `start-monitor.cmd` skriver den gjeldende adressen. Visning krever ikke innlogging. For å redigere paneler: `admin` / `admin`.

Ikke videresend port 3000 fra ruteren.

Fra en annen by, med Tailscale innlogget på PC-en og telefonen med samme konto:

`http://100.113.46.25:3000/d/pc-oversikt`

## Start og stopp

- Dobbeltklikk `start-monitor.cmd`
- Dobbeltklikk `stop-monitor.cmd`
- Når PC-en er på, starter det av seg selv, også før noen logger inn (oppgaven heter `PC-overvaking`)

Første gang telefonen skal inn: høyreklikk `open-firewall.cmd` og velg Kjør som administrator. Det åpner bare port 3000 på private nett.

## Hva som vises

- CPU-temperatur fra hovedkortets ACPI-sone TZ00
- GPU-temperatur, effekt, vifte og klokke fra RTX 2080 Ti
- Bruk i prosent for CPU, GPU, RAM og GPU-minne
- Disk og nettverk

RTX 2080 Ti har ingen sensor for temperatur på videominnet. GPU-minne vises derfor som hvor fullt de 11 GB er.

CPU-temperaturen er hovedkortets termiske sone, ikke en måling per kjerne. Den skal stige når prosessoren belastes.

Prometheus beholder 7 dager med data, og maks 1 GB, fordi C: er nesten full.
