#!/usr/bin/env python3
"""Prometheus-eksportør for NVIDIA-GPU og ACPI-temperatur på Windows.

Leser nvidia-smi og Windows sine termiske soner. HTTP-svaret er ferdig
cachet, så Prometheus ikke venter på nvidia-smi eller PowerShell.
"""

from __future__ import annotations

import base64
import hashlib
import ipaddress
import json
import os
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
# HELP autopoker_site_visitor_last_seen Unix time of the latest autopoker.net page view from one visitor.
# TYPE autopoker_site_visitor_last_seen gauge
# HELP autopoker_cloudflare_uniques Unique visitors reported by Cloudflare for one time window.
# TYPE autopoker_cloudflare_uniques gauge
# HELP autopoker_cloudflare_up 1 if the latest Cloudflare analytics read succeeded.
# TYPE autopoker_cloudflare_up gauge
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


VISITOR_LOG = r"C:\Users\sonde\Desktop\pokerfl\live\nginx-1.28.0\logs\visitors.log"
VISITOR_STATE = r"C:\Users\sonde\Desktop\systemmonitor\data\site-visitors.json"
OWNER_IPS = r"C:\Users\sonde\Desktop\systemmonitor\data\owner-ips.txt"
VISITOR_KEEP_SECONDS = 32 * 24 * 3600


def _owner_ips() -> set[str]:
    path = OWNER_IPS
    if not os.path.exists(path):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        public = ""
        try:
            with urllib.request.urlopen("https://api.ipify.org", timeout=4) as response:
                public = response.read().decode("ascii", "replace").strip()
            ipaddress.ip_address(public)
        except Exception:
            public = ""
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("# One address per line. Visits from these addresses are not counted.\n")
            if public:
                handle.write(public + "\n")
    owners: set[str] = set()
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.split("#", 1)[0].strip()
                if not line:
                    continue
                try:
                    owners.add(str(ipaddress.ip_address(line)))
                except ValueError:
                    continue
    except OSError:
        return owners
    return owners


def _ignored_visitor(raw_ip: str, owners: set[str]) -> bool:
    if not raw_ip or raw_ip == "-":
        return True
    try:
        address = ipaddress.ip_address(raw_ip)
    except ValueError:
        return True
    if (
        address.is_private
        or address.is_loopback
        or address.is_link_local
        or address.is_reserved
        or address.is_multicast
    ):
        return True
    return str(address) in owners


def read_site_visitors() -> list[str]:
    owners = _owner_ips()
    state: dict[str, object] = {"offset": 0, "salt": "", "seen": {}}
    try:
        with open(VISITOR_STATE, encoding="utf-8") as handle:
            loaded = json.load(handle)
        if isinstance(loaded, dict):
            state.update(loaded)
    except (OSError, json.JSONDecodeError):
        pass
    if not isinstance(state.get("salt"), str) or not state["salt"]:
        state["salt"] = hashlib.sha256(str(time.time()).encode("ascii")).hexdigest()
    seen = state.get("seen")
    if not isinstance(seen, dict):
        seen = {}
    offset = int(state.get("offset") or 0)
    try:
        with open(VISITOR_LOG, "rb") as handle:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            if offset > size:
                offset = 0
            handle.seek(offset)
            chunk = handle.read()
            offset = handle.tell()
    except OSError:
        chunk = b""
    now = time.time()
    salt = str(state["salt"])
    for raw_line in chunk.decode("utf-8", "replace").splitlines():
        parts = raw_line.split("|", 3)
        if len(parts) < 4:
            continue
        _when, status, raw_ip, uri = parts
        if status != "200" or uri not in {"/", "/index.html"}:
            continue
        if _ignored_visitor(raw_ip.strip(), owners):
            continue
        digest = hashlib.sha256((salt + raw_ip.strip()).encode("utf-8")).hexdigest()[:16]
        seen[digest] = now
    seen = {
        visitor: stamp
        for visitor, stamp in seen.items()
        if isinstance(stamp, (int, float)) and now - float(stamp) <= VISITOR_KEEP_SECONDS
    }
    try:
        os.makedirs(os.path.dirname(VISITOR_STATE), exist_ok=True)
        temporary = VISITOR_STATE + ".tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump({"offset": offset, "salt": salt, "seen": seen}, handle)
        os.replace(temporary, VISITOR_STATE)
    except OSError:
        pass
    return [
        f'autopoker_site_visitor_last_seen{{visitor="{visitor}"}} {float(stamp):.0f}'
        for visitor, stamp in sorted(seen.items())
    ]


CF_TOKEN_FILE = r"C:\Users\sonde\Desktop\systemmonitor\data\cloudflare-analytics.token"
CF_CERT = os.path.expanduser(r"~\.cloudflared\cert.pem")
CF_CACHE_SECONDS = 300
_cf_cache_at = 0.0
_cf_cache_lines: list[str] = []


def _cloudflare_token() -> str:
    try:
        text = open(CF_TOKEN_FILE, encoding="utf-8").read()
    except OSError:
        return ""
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            return line
    return ""


def _cloudflare_zone() -> str:
    try:
        text = open(CF_CERT, encoding="utf-8").read()
    except OSError:
        return ""
    body = "".join(
        line.strip()
        for line in text.splitlines()
        if line.strip() and not line.startswith("-----")
    )
    pad = "=" * ((4 - len(body) % 4) % 4)
    try:
        info = json.loads(base64.b64decode(body + pad))
    except (json.JSONDecodeError, ValueError):
        return ""
    zone = info.get("zoneID") if isinstance(info, dict) else ""
    return zone if isinstance(zone, str) else ""


def _unique_count(payload: dict) -> int | None:
    result = payload.get("result")
    if not isinstance(result, dict):
        return None
    totals = result.get("totals")
    if not isinstance(totals, dict):
        return None
    uniques = totals.get("uniques")
    if isinstance(uniques, dict):
        uniques = uniques.get("all")
    if isinstance(uniques, (int, float)):
        return int(uniques)
    return None


def read_cloudflare() -> list[str]:
    """Cloudflare unique visitors for autopoker.net.

    The tunnel login cannot read analytics. Put a token with Zone Analytics
    Read in data/cloudflare-analytics.token, one line, no quotes.
    """
    global _cf_cache_at, _cf_cache_lines
    now = time.time()
    if _cf_cache_lines and now - _cf_cache_at < CF_CACHE_SECONDS:
        return list(_cf_cache_lines)
    token = _cloudflare_token()
    zone = _cloudflare_zone()
    if not token or not zone:
        _cf_cache_at = now
        _cf_cache_lines = ["autopoker_cloudflare_up 0"]
        return list(_cf_cache_lines)
    windows = (("24h", 1440), ("7d", 10080), ("14d", 20160), ("30d", 43200))
    lines: list[str] = []
    for name, minutes in windows:
        url = (
            "https://api.cloudflare.com/client/v4/zones/"
            f"{zone}/analytics/dashboard?since=-{minutes}&until=0"
        )
        request = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
        try:
            with urllib.request.urlopen(request, timeout=12) as response:
                payload = json.loads(response.read().decode("utf-8"))
        except (OSError, json.JSONDecodeError, ValueError):
            continue
        if not isinstance(payload, dict) or not payload.get("success"):
            continue
        count = _unique_count(payload)
        if count is None:
            continue
        lines.append(f'autopoker_cloudflare_uniques{{window="{name}"}} {count}')
    if lines:
        lines.append("autopoker_cloudflare_up 1")
        _cf_cache_lines = lines
        _cf_cache_at = now
        return list(lines)
    if _cf_cache_lines and now - _cf_cache_at < 3600 and "autopoker_cloudflare_up 1" in _cf_cache_lines:
        return list(_cf_cache_lines)
    _cf_cache_at = now
    _cf_cache_lines = ["autopoker_cloudflare_up 0"]
    return list(_cf_cache_lines)


class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.body = HELP + "hw_exporter_scrape_success 0\n"

    def update(self) -> None:
        gpu = read_gpu()
        thermal = read_thermal()
        site = read_autopoker()
        visitors = read_site_visitors()
        cloudflare = read_cloudflare()
        ok = 1 if any(line.startswith("gpu_") for line in gpu) else 0
        payload = (
            HELP
            + "\n".join(gpu + thermal + site + visitors + cloudflare)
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
