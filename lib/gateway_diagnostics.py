"""Read the active gateway policy and measure its outbound VPN."""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import fcntl
from http.client import HTTPException, HTTPResponse
import ipaddress
import json
import os
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time


DNS_ADDRESS = "1.1.1.1"
HTTPS_ADDRESS = "8.8.8.8"
HTTPS_HOST = "dns.google"
HISTORY_LIMIT = 20
ROUTE_LABEL = {"block": "BLOCK", "direct": "DIRECT", "tunnel": "VPN"}


def match_element(address, elements):
    for element in elements:
        if isinstance(element, str):
            if address == ipaddress.IPv4Address(element):
                return element
        elif "prefix" in element:
            prefix = element["prefix"]
            network = ipaddress.IPv4Network(f'{prefix["addr"]}/{prefix["len"]}')
            if address in network:
                return str(network)
        elif "range" in element:
            start, end = element["range"]
            if ipaddress.IPv4Address(start) <= address <= ipaddress.IPv4Address(end):
                return f"{start}–{end}"
        else:
            raise ValueError("Неизвестный формат элемента IPv4 в nftables")
    return None


def explain(address, session_id, match_action, default_action):
    address = ipaddress.IPv4Address(address)
    objects = json.load(sys.stdin)["nftables"]
    chains = {item["chain"]["name"]: item["chain"] for item in objects if "chain" in item}
    sets = {item["set"]["name"]: item["set"] for item in objects if "set" in item}
    if (chains.get("apm_session", {}).get("comment") != f"apm-{session_id}"
            or "classify" not in chains or "destinations" not in sets):
        raise ValueError("Активная политика шлюза не подтверждена")
    if address in ipaddress.IPv4Network("169.254.0.0/16"):
        print(f"{address} → BLOCK (link-local 169.254.0.0/16)")
        return
    forced = match_element(address, sets.get("force_tunnel", {}).get("elem", []))
    if forced:
        print(f"{address} → VPN (принудительный VPN, {forced})")
        return
    matched = match_element(address, sets["destinations"].get("elem", []))
    if matched:
        print(f"{address} → {ROUTE_LABEL[match_action]} (обычный список, {matched})")
    else:
        print(f"{address} → {ROUTE_LABEL[default_action]} (действие по умолчанию)")


def bind_probe(sock, interface, index):
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, interface.encode() + b"\0")
    if socket.if_nametoindex(interface) != index:
        raise OSError("Индекс исходящего интерфейса изменился")
    sock.settimeout(2)


def dns_probe(interface, index):
    transaction = os.urandom(2)
    # One recursive A query for example.com; the connected socket filters replies.
    query = transaction + b"\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"
    query += b"\x07example\x03com\x00\x00\x01\x00\x01"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        bind_probe(sock, interface, index)
        sock.connect((DNS_ADDRESS, 53))
        sock.send(query)
        reply = sock.recv(4096)
    if len(reply) < 12 or reply[:2] != transaction:
        return "некорректный ответ DNS"
    flags, questions, answers = struct.unpack_from("!HHH", reply, 2)
    if not flags & 0x8000 or flags & 0x020F or questions != 1 or not answers:
        return "нет успешного ответа DNS"
    return None


def https_probe(interface, index, context):
    # Fixed IPv4 allows HTTPS to be checked even during DNS failure.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        bind_probe(sock, interface, index)
        sock.connect((HTTPS_ADDRESS, 443))
        with context.wrap_socket(sock, server_hostname=HTTPS_HOST) as tls:
            tls.sendall(f"GET /resolve?name=example.com&type=A HTTP/1.1\r\n"
                        f"Host: {HTTPS_HOST}\r\nConnection: close\r\n\r\n".encode("ascii"))
            with HTTPResponse(tls) as response:
                response.begin()
                if response.status != 200:
                    return f"HTTP {response.status}"
    return None


def sample(probe, *args):
    try:
        return probe(*args)
    except TimeoutError:
        return "таймаут"
    except (OSError, HTTPException) as error:
        return str(error)


def latest_handshake(interface):
    command = ["awg", "show", interface, "latest-handshakes"]
    if os.geteuid() != 0:
        command = ["sudo", "-n", "timeout", "2", *command]
    try:
        result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                                text=True, timeout=3, check=True)
    except (OSError, subprocess.SubprocessError):
        return None
    fields = result.stdout.split()
    if len(fields) == 2 and fields[1].isascii() and fields[1].isdigit():
        stamp = int(fields[1])
        if 0 < stamp <= time.time():
            return stamp
    return None


def utc(stamp):
    return datetime.fromtimestamp(stamp, timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def read_history(path):
    try:
        records = json.loads(path.read_text())
    except FileNotFoundError:
        return []
    if not isinstance(records, list):
        raise ValueError("Повреждена история проверок шлюза")
    return records


def snapshot_history(path, interface, session):
    if not interface:
        return []
    try:
        if path.is_symlink() or (path.exists() and not path.is_file()):
            raise ValueError("Небезопасный файл истории")
        return [
            {
                "start": float(record["start"]),
                "end": float(record["end"]),
                "currentSession": bool(session and record.get("session") == session),
                "checks": {
                    protocol: {
                        "ok": int(stats["ok"]),
                        "total": int(stats["total"]),
                        "incidents": [
                            {
                                "start": float(item["start"]),
                                "recovered": float(item["recovered"]) if item["recovered"] is not None else None,
                            }
                            for item in stats["incidents"]
                        ],
                    }
                    for protocol, stats in record["checks"].items() if protocol in ("DNS", "HTTPS")
                },
            }
            for record in reversed(read_history(path)[-HISTORY_LIMIT:]) if record["interface"] == interface
        ]
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return None


def snapshot_link(interface):
    if not interface:
        return None
    try:
        result = subprocess.run(["ip", "-j", "-s", "link", "show", "dev", interface],
                                capture_output=True, check=True, timeout=2)
        link, = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    counters = link.get("stats64", link.get("stats", {}))
    return {"up": "UP" in link["flags"], "mtu": link["mtu"],
            "rx": counters.get("rx", {}).get("bytes"), "tx": counters.get("tx", {}).get("bytes")}


def snapshot(path, phase, session, policy, tunnel, route, ingress, wan, interface, match_action, default_action,
             zapret_queue="", zapret_ready="0"):
    payload = {
        "version": 1,
        "observedAt": time.time(),
        "phase": phase,
        "policy": {"verified": policy == "1", "match": match_action or None, "default": default_action or None},
        "ingress": {"interface": ingress or None, "link": snapshot_link(ingress)},
        "wan": {"interface": wan or None, "link": snapshot_link(wan)},
        "vpn": {
            "interface": interface or None,
            "link": snapshot_link(interface) if tunnel == "1" else None,
            "routeVerified": route == "1",
            "handshake": latest_handshake(interface) if tunnel == "1" else None,
            "history": snapshot_history(Path(path), interface, session),
        },
    }
    if zapret_queue:
        payload["vpn"]["zapret2"] = {"queue": int(zapret_queue), "ready": zapret_ready == "1"}
    print(json.dumps(payload, allow_nan=False))


def write_history(path, record):
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        records = read_history(path)
        records.append(record)
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as staged:
            temporary = Path(staged.name)
            try:
                json.dump(records[-HISTORY_LIMIT:], staged)
                staged.close()
                temporary.replace(path)
            finally:
                temporary.unlink(missing_ok=True)


def print_record(record):
    print(f'{utc(record["start"])} — {utc(record["end"])} ({record["interface"]})')
    for protocol, stats in record["checks"].items():
        print(f'  {protocol}: {stats["ok"]}/{stats["total"]} успешных проверок')
        for incident in stats["incidents"]:
            recovery = utc(incident["recovered"]) if incident["recovered"] else "до конца проверки"
            print(f'    Сбой: {utc(incident["start"])} → {recovery}')
    last = record["handshake"]
    print(f'  Последний handshake: {utc(last) if last else "неизвестен"}')


def watch(interface, seconds, path, session):
    index = socket.if_nametoindex(interface)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        bind_probe(sock, interface, index)
    context = ssl.create_default_context()
    checks = {name: {"ok": 0, "total": 0, "incidents": []} for name in ("DNS", "HTTPS")}
    print(f"Исходящий VPN {interface}: DNS {DNS_ADDRESS}, HTTPS {HTTPS_HOST}. "
          "Проверка с VPS №1.", flush=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        start = time.time()
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            next_sample = time.monotonic() + 3
            stamp = time.time()
            probes = {
                "DNS": pool.submit(sample, dns_probe, interface, index),
                "HTTPS": pool.submit(sample, https_probe, interface, index, context),
            }
            results = []
            for protocol, probe in probes.items():
                error = probe.result()
                stats = checks[protocol]
                stats["total"] += 1
                incidents = stats["incidents"]
                active = incidents and incidents[-1]["recovered"] is None
                if error is None:
                    stats["ok"] += 1
                    if active:
                        incidents[-1]["recovered"] = stamp
                elif not active:
                    incidents.append({"start": stamp, "recovered": None})
                results.append(f"{protocol}={'OK' if error is None else error}")
            print(f"{utc(stamp)}  " + "  ".join(results), flush=True)
            time.sleep(max(0, min(deadline, next_sample) - time.monotonic()))
    record = {"start": start, "end": time.time(), "interface": interface, "session": session,
              "checks": checks, "handshake": latest_handshake(interface)}
    write_history(path, record)
    print_record(record)
    return int(any(stats["incidents"] for stats in checks.values()))


def main(args):
    mode, *values = args
    if mode == "explain":
        explain(*values)
    elif mode == "snapshot":
        snapshot(*values)
    elif mode == "watch":
        interface, seconds, path, session = values
        return watch(interface, int(seconds), Path(path), session)
    elif mode == "history":
        records = read_history(Path(values[0]))
        if not records:
            print("История проверок шлюза пуста")
        for record in reversed(records):
            print_record(record)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, KeyError) as error:
        print(f"Диагностика шлюза: {error}", file=sys.stderr)
        sys.exit(2)
    except KeyboardInterrupt:
        sys.exit(130)
