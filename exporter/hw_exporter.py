#!/usr/bin/env python3
"""Prometheus-eksportør for NVIDIA-GPU og ACPI-temperatur på Windows.

Leser nvidia-smi og Windows sine termiske soner. HTTP-svaret er ferdig
cachet, så Prometheus ikke venter på nvidia-smi eller PowerShell.
"""

from __future__ import annotations

import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTEN = ("127.0.0.1", 9835)
INTERVAL_SECONDS = 5
CREATE_NO_WINDOW = 0x08000000

HELP = """\
# HELP gpu_temperature_celsius GPU-kjernetemperatur i celsius.
# TYPE gpu_temperature_celsius gauge
# HELP gpu_utilization_percent GPU-bruk i prosent.
# TYPE gpu_utilization_percent gauge
# HELP gpu_memory_utilization_percent Aktivitet på GPU-minnebussen i prosent.
# TYPE gpu_memory_utilization_percent gauge
# HELP gpu_memory_used_bytes Brukt GPU-minne i byte.
# TYPE gpu_memory_used_bytes gauge
# HELP gpu_memory_total_bytes Totalt GPU-minne i byte.
# TYPE gpu_memory_total_bytes gauge
# HELP gpu_power_watts GPU-effekt i watt.
# TYPE gpu_power_watts gauge
# HELP gpu_fan_speed_percent GPU-vifte i prosent.
# TYPE gpu_fan_speed_percent gauge
# HELP gpu_clock_mhz GPU-kjernens klokke i MHz.
# TYPE gpu_clock_mhz gauge
# HELP gpu_memory_clock_mhz GPU-minnets klokke i MHz.
# TYPE gpu_memory_clock_mhz gauge
# HELP cpu_temperature_celsius Temperatur fra ACPI-termisk sone, omregnet fra kelvin.
# TYPE cpu_temperature_celsius gauge
# HELP hw_exporter_scrape_success 1 hvis siste innsamling fikk GPU-data.
# TYPE hw_exporter_scrape_success gauge
# HELP autopoker_http_up 1 hvis en lokal Autopoker-adresse svarer OK.
# TYPE autopoker_http_up gauge
# HELP autopoker_site_up 1 hvis landing, spillside og spillserver alle svarer.
# TYPE autopoker_site_up gauge
"""


def _escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def _num(raw: str) -> float | None:
    raw = raw.strip()
    if raw in {"", "[N/A]", "[Not Supported]", "N/A", "Not Supported"}:
        return None
    try:
        return float(raw)
    except ValueError:
        return None


def _run(args: list[str], timeout: int) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
        creationflags=CREATE_NO_WINDOW,
    )


def read_gpu() -> list[str]:
    query = ",".join(
        [
            "index",
            "name",
            "temperature.gpu",
            "utilization.gpu",
            "utilization.memory",
            "memory.used",
            "memory.total",
            "power.draw",
            "fan.speed",
            "clocks.gr",
            "clocks.mem",
        ]
    )
    try:
        proc = _run(
            ["nvidia-smi", f"--query-gpu={query}", "--format=csv,noheader,nounits"],
            timeout=15,
        )
    except Exception as exc:
        return [f"# gpu scrape error: {exc}"]

    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "nvidia-smi feilet").strip().replace("\n", " ")
        return [f"# nvidia-smi: {err}"]

    lines: list[str] = []
    for row in proc.stdout.splitlines():
        parts = [part.strip() for part in row.split(",")]
        if len(parts) < 11:
            continue
        index, name, temp, util, memutil, mem_used, mem_total, power, fan, clock, memclock = parts[:11]
        labels = f'gpu="{_escape(index)}",name="{_escape(name)}"'

        def gauge(metric: str, value: str, scale: float = 1.0) -> None:
            number = _num(value)
            if number is None:
                return
            lines.append(f"{metric}{{{labels}}} {number * scale}")

        gauge("gpu_temperature_celsius", temp)
        gauge("gpu_utilization_percent", util)
        gauge("gpu_memory_utilization_percent", memutil)
        gauge("gpu_memory_used_bytes", mem_used, 1024 * 1024)
        gauge("gpu_memory_total_bytes", mem_total, 1024 * 1024)
        gauge("gpu_power_watts", power)
        gauge("gpu_fan_speed_percent", fan)
        gauge("gpu_clock_mhz", clock)
        gauge("gpu_memory_clock_mhz", memclock)
    return lines


def read_autopoker() -> list[str]:
    checks = {
        "landing": "http://127.0.0.1:8081/",
        "play": "http://127.0.0.1:8081/play/",
        "game": "http://127.0.0.1:8080/metrics",
    }
    lines: list[str] = []
    oks: list[int] = []
    for name, url in checks.items():
        ok = 0
        try:
            request = urllib.request.Request(url, method="GET")
            with urllib.request.urlopen(request, timeout=3) as response:
                if 200 <= response.status < 400:
                    ok = 1
        except Exception:
            ok = 0
        lines.append(f'autopoker_http_up{{check="{name}"}} {ok}')
        oks.append(ok)
    site = 1 if oks and all(oks) else 0
    lines.append(f"autopoker_site_up {site}")
    return lines


def read_thermal() -> list[str]:
    script = (
        "Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation "
        "| ForEach-Object { '{0}|{1}' -f $_.Name, $_.Temperature }"
    )
    try:
        proc = _run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", script],
            timeout=25,
        )
    except Exception as exc:
        return [f"# thermal scrape error: {exc}"]

    lines: list[str] = []
    for row in proc.stdout.splitlines():
        if "|" not in row:
            continue
        name, raw = row.split("|", 1)
        kelvin = _num(raw)
        if kelvin is None or kelvin < 200 or kelvin > 450:
            continue
        zone = name.replace("\\_TZ.", "").replace("_TZ.", "").strip("\\").strip()
        if not zone:
            zone = name.strip()
        celsius = kelvin - 273.15
        lines.append(
            f'cpu_temperature_celsius{{zone="{_escape(zone)}",source="acpi"}} {celsius:.2f}'
        )
    return lines


class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.body = HELP + "hw_exporter_scrape_success 0\n"

    def update(self) -> None:
        gpu = read_gpu()
        thermal = read_thermal()
        site = read_autopoker()
        ok = 1 if any(line.startswith("gpu_") for line in gpu) else 0
        payload = (
            HELP
            + "\n".join(gpu + thermal + site)
            + f"\nhw_exporter_scrape_success {ok}\n"
        )
        with self.lock:
            self.body = payload


state = State()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path.split("?", 1)[0] != "/metrics":
            self.send_response(404)
            self.end_headers()
            return
        with state.lock:
            payload = state.body.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, fmt: str, *args: object) -> None:
        return


def collect_loop() -> None:
    while True:
        started = time.time()
        try:
            state.update()
        except Exception:
            pass
        time.sleep(max(1.0, INTERVAL_SECONDS - (time.time() - started)))


def main() -> None:
    state.update()
    threading.Thread(target=collect_loop, daemon=True).start()
    ThreadingHTTPServer(LISTEN, Handler).serve_forever()


if __name__ == "__main__":
    main()
