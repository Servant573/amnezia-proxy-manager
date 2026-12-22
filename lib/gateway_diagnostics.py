"""Read the active gateway policy and measure its outbound VPN."""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
from http.client import HTTPException, HTTPResponse
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time

import isp


DNS_ADDRESS = "1.1.1.1"
HTTPS_ADDRESS = "8.8.8.8"
HTTPS_HOST = "dns.google"
HISTORY_LIMIT = 20
ROUTE_LABEL = {"block": "BLOCK", "direct": "DIRECT", "tunnel": "VPN"}


def bounds(element):
    if isinstance(element, str):
        network = ipaddress.IPv4Network(element, strict=False)
    elif "prefix" in element:
        prefix = element["prefix"]
        network = ipaddress.IPv4Network(f'{prefix["addr"]}/{prefix["len"]}')
    elif "range" in element:
        start, end = element["range"]
        return int(ipaddress.IPv4Address(start)), int(ipaddress.IPv4Address(end))
    else:
        raise ValueError("Неизвестный формат элемента IPv4 в nftables")
    return int(network.network_address), int(network.broadcast_address)


def format_range(start, end):
    first = ipaddress.IPv4Address(start)
    if start == end:
        return str(first)
    size = end - start + 1
    if size & (size - 1) == 0 and start % size == 0:
        return f"{first}/{33 - size.bit_length()}"
    return f"{first}–{ipaddress.IPv4Address(end)}"


def policy_id(session):
    return hashlib.sha256(session.encode()).hexdigest()[:16] if session else None


def active_sets(session_id):
    objects = json.load(sys.stdin)["nftables"]
    chains = {item["chain"]["name"]: item["chain"] for item in objects if "chain" in item}
    sets = {item["set"]["name"]: item["set"].get("elem", []) for item in objects if "set" in item}
    if (chains.get("apm_session", {}).get("comment") != f"apm-{session_id}"
            or "classify" not in chains or "destinations" not in sets):
        raise ValueError("Активная политика шлюза не подтверждена")
    return sets


def rules(sets, match_action, default_action):
    # Same precedence as gateway_activate. Only ISP has a separate non-TCP action.
    yield ["169.254.0.0/16"], "BLOCK", "link-local", None
    yield sets.get("blocked", []), "BLOCK", "список блокировки", None
    yield sets.get("force_tunnel", []), "VPN", "принудительный VPN", None
    for name, entries in sets.items():
        if re.fullmatch(r"isp_[0-9]+", name):
            label = "ISP #" + name[4:]
            yield entries, label, label + " · только TCP", int(name[4:])
    yield sets["destinations"], ROUTE_LABEL[match_action], "обычный список", None
    yield ["0.0.0.0/0"], ROUTE_LABEL[default_action], "действие по умолчанию", None


def explain(address, session_id, match_action, default_action, output=""):
    ip = int(ipaddress.IPv4Address(address))
    for entries, label, reason, number in rules(active_sets(session_id), match_action, default_action):
        for element in entries:
            start, end = bounds(element)
            if not start <= ip <= end:
                continue
            prefix = None if reason == "действие по умолчанию" else format_range(start, end)
            if output == "--json":
                print(json.dumps(dict(address=address, policyId=policy_id(session_id),
                                      tcp=label, udp="BLOCK" if number else label, isp=number,
                                      reason=reason, prefix=prefix)))
            elif number:
                print(f"{address} → {label} (TCP, {prefix}), остальное BLOCK")
            else:
                detail = f"{reason}, {prefix}" if prefix else reason
                if reason == "link-local":
                    detail = f"{reason} {prefix}"
                print(f"{address} → {label} ({detail})")
            return


def route_changes(current, candidate):
    # Sweep prefix boundaries, including overlaps and the two default routes.
    events = []
    for side, policy in enumerate((current, candidate)):
        for priority, (entries, label, _, number) in enumerate(policy):
            action = (label, "BLOCK" if number else label)
            for entry in entries:
                start, end = bounds(entry)
                events.append((start, side, priority, action, 1))
                events.append((end + 1, side, priority, action, -1))
    active = [{}, {}]
    changes = []
    previous = 0
    for point, side, priority, action, delta in sorted(events):
        if previous < point:
            before, after = (min(table)[1] for table in active)
            if before != after:
                if changes and changes[-1][1] == previous and changes[-1][2:] == [before, after]:
                    changes[-1][1] = point
                else:
                    changes.append([previous, point, before, after])
            previous = point
        # A draft can contain several overlapping prefixes for one action.
        key = (priority, action)
        table = active[side]
        table[key] = table.get(key, 0) + delta
        if not table[key]:
            del table[key]

    rows = []
    for start, stop, before, after in changes:
        rows.append(dict(destination=format_range(start, stop - 1), before=before, after=after,
                         blocked=any(old != "BLOCK" and new == "BLOCK" for old, new in zip(before, after))))
    return rows


def diff(session, match, default, new_match, new_default, external):
    current = rules(active_sets(session), match, default)
    with os.fdopen(3) as data:
        proposed = {name: data.readline().split() for name in ("blocked", "force_tunnel", "destinations")}
        for i, line in enumerate(data, 1):
            if line.strip():
                proposed[f"isp_{i}"] = line.strip().split(",")
    rows = route_changes(current, rules(proposed, new_match, new_default))
    print(json.dumps(dict(policyId=policy_id(session), external=external == "1", rows=rows,
                          beforeDefault=ROUTE_LABEL[default], afterDefault=ROUTE_LABEL[new_default])))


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


def timed(probe, *args):
    start = time.monotonic()
    error = sample(probe, *args)
    return error, round((time.monotonic() - start) * 1000, 2) if error is None else None


def system_echo(interface, index, size, timeout=2):
    """Use iputils only on the original device, with the same IPv4 DF payload."""
    try:
        # A numeric IPv4 argument to ping -I selects a source address instead of a device.
        if socket.if_nametoindex(interface) != index or re.fullmatch(r"[0-9.]+", interface):
            return None
        result = subprocess.run(
            ["ping", "-4", "-n", "-q", "-I", interface, "-c", "1", "-W", str(timeout),
             "-M", "do", "-s", str(size - 28), DNS_ADDRESS],
            env={**os.environ, "LC_ALL": "C"}, capture_output=True, timeout=timeout + 1)
        if socket.if_nametoindex(interface) != index:
            return None
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode == 0:
        match = re.search(rb"min/avg/max/[^ ]+ = [0-9.]+/([0-9]+(?:[.][0-9]+)?)/", result.stdout)
        return round(float(match[1]), 2) if match else None
    if b"message too long" in result.stderr.lower():
        return "too-large"
    if result.returncode == 1 and b"1 packets transmitted, 0 received, 100% packet loss" in result.stdout:
        return "timeout"
    return None


def echo(interface, index, size, timeout=2):
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_ICMP)
    except PermissionError:
        return system_echo(interface, index, size, timeout)
    except OSError:
        return None
    try:
        with sock:
            bind_probe(sock, interface, index)
            sock.settimeout(timeout)
            # IP_MTU_DISCOVER = 10, IP_PMTUDISC_DO = 2. Size includes both IPv4 and ICMP headers.
            sock.setsockopt(socket.IPPROTO_IP, 10, 2)
            sock.connect((DNS_ADDRESS, 0))
            payload = os.urandom(size - 28)
            request = struct.pack("!BBHHH", 8, 0, 0, 0, 1) + payload
            start = time.monotonic()
            sock.send(request)
            try:
                reply = sock.recv(size)
            except TimeoutError:
                return "timeout"
            if reply[0:2] == bytes(2) and reply[8:] == payload:
                return round((time.monotonic() - start) * 1000, 2)
    except OSError as error:
        if error.errno == errno.EMSGSIZE:
            return "too-large"
    return None


def adaptive_mtu(interface, index, limit):
    """Bounded search for a working inner IPv4 packet size on this link."""
    if not 576 <= limit <= 9000:
        raise ValueError("Недопустимый предел MTU")
    deadline = time.monotonic() + 10

    def probe(size):
        for _ in range(2):
            if time.monotonic() >= deadline:
                return None
            result = echo(interface, index, size, timeout=0.5)
            if isinstance(result, (float, int)):
                return True
            if result == "too-large":
                return False
            if result is None:
                return None
        return False

    top = probe(limit)
    if top:
        return "confirmed", limit
    if top is None or not probe(576):
        return "unverified", limit
    low, high = 576, limit
    while high - low > 16:
        mid = (low + high) // 2
        ok = probe(mid)
        if ok is None:
            return "unverified", limit
        if ok:
            low = mid
        else:
            high = mid
    # Distinguish a size-dependent failure from an outage during the search.
    if not probe(low):
        return "unverified", limit
    return "limited", low


def rates(before, after, duration):
    if (not before or not after or not before["up"] or not after["up"] or duration <= 0
            or before["index"] != after["index"]):
        return {}
    return {key + "Bps": round((after[key] - before[key]) / duration) for key in ("rx", "tx")
            if before[key] is not None and after[key] is not None and after[key] >= before[key]}


def summarize(points, mtu):
    rtts = [p["echo"] for p in points if isinstance(p["echo"], (int, float))]
    lost = sum(p["echo"] == "timeout" for p in points)
    full = [p["df"] for p in points if p["df"] is not None]
    status = "unknown"
    if any(isinstance(v, (int, float)) for v in full):
        status = "confirmed"
    elif "too-large" in full:
        status = "too-large"
    elif sum(isinstance(p["echo"], (int, float)) and p["df"] == "timeout" for p in points) >= 2:
        status = "no-reply"
    return {"rttMs": round(sum(rtts) / len(rtts), 2) if rtts else None,
            "sent": len(rtts) + lost, "lost": lost, "mtu": mtu, "mtuStatus": status,
            "samples": points}


def public_quality(quality):
    if not quality:
        return None
    points = []
    for row in quality["samples"][-100:]:
        def value(key):
            item = row.get(key)
            if isinstance(item, (int, float)) and math.isfinite(item) and item >= 0:
                return item
            if key in ("echo", "df") and item in ("timeout", "too-large"):
                return item
            return None
        points.append({k: value(k) for k in ("at", "dnsMs", "httpsMs", "echo", "df", "rxBps", "txBps")})
    return summarize(points, int(quality["mtu"]) if quality.get("mtu") else None)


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
                "quality": public_quality(record.get("quality")),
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
    data = {"index": link.get("ifindex"), "up": "UP" in link["flags"], "mtu": link["mtu"]}
    for direction in ("rx", "tx"):
        stats = counters.get(direction, {})
        data[direction] = stats.get("bytes")
        for field in ("packets", "errors", "dropped"):
            data[direction + field.capitalize()] = stats.get(field)
    return data


def snapshot(path, phase, session, policy, tunnel, route, ingress, wan, interface, match_action, default_action,
             zapret_queue="", zapret_rules="0", zapret_listener="0", isp_count="0", mtu_mode="", mtu_result=""):
    payload = {
        "version": 1,
        "observedAt": time.time(),
        "phase": phase,
        "policyId": policy_id(session),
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
    if tunnel == "1" and mtu_mode:
        payload["vpn"]["mtuMode"] = mtu_mode
        if mtu_result:
            status, limit = mtu_result.split(":")
            payload["vpn"]["mtuResult"] = {"status": status, "limit": int(limit)}
    if int(isp_count):
        payload["policy"]["ispCount"] = int(isp_count)
        if session:
            try:
                payload["isp"] = isp.request(session)
            except (OSError, ValueError):
                payload["isp"] = None
    if zapret_queue:
        payload["vpn"]["zapret2"] = {
            "queue": int(zapret_queue), "rules": zapret_rules == "1", "listener": zapret_listener == "1",
            "ready": zapret_rules == zapret_listener == "1",
        }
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
    quality = record.get("quality")
    if quality:
        rtt = quality["rttMs"]
        loss = f'{quality["lost"]}/{quality["sent"]}' if quality["sent"] else "нет данных"
        mtu_status = {"confirmed": "подтверждён", "too-large": "слишком велик",
                      "no-reply": "нет ответа на крупные пакеты", "unknown": "нет данных"}
        print(f'  ICMP {DNS_ADDRESS}: RTT {str(rtt) + " мс" if rtt is not None else "нет данных"}, '
              f'без ответа {loss}. MTU {quality["mtu"] or "?"} (DF): {mtu_status[quality["mtuStatus"]]}')
        for name, key in (("RX", "rxBps"), ("TX", "txBps")):
            values = [point[key] for point in quality["samples"] if point.get(key) is not None]
            if values:
                print(f"  {name} интерфейса, максимум за интервал: {max(values) * 8 / 1000:.2f} кбит/с")
    last = record["handshake"]
    print(f'  Последний handshake: {utc(last) if last else "неизвестен"}')


def watch(interface, seconds, path, session):
    index = socket.if_nametoindex(interface)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        bind_probe(sock, interface, index)
    context = ssl.create_default_context()
    checks = {name: {"ok": 0, "total": 0, "incidents": []} for name in ("DNS", "HTTPS")}
    print(f"Исходящий VPN {interface}: DNS {DNS_ADDRESS}, HTTPS {HTTPS_HOST}. "
          "Проверка со шлюза.", flush=True)
    previous = snapshot_link(interface)
    mtu = previous["mtu"] if previous else None
    points = []
    with ThreadPoolExecutor(max_workers=4) as pool:
        start = time.time()
        last_tick = time.monotonic()
        deadline = last_tick + seconds
        while time.monotonic() < deadline:
            next_sample = time.monotonic() + 3
            stamp = time.time()
            probes = {
                "DNS": pool.submit(timed, dns_probe, interface, index),
                "HTTPS": pool.submit(timed, https_probe, interface, index, context),
            }
            small = pool.submit(echo, interface, index, 84)
            large = pool.submit(echo, interface, index, mtu) if mtu and 576 <= mtu <= 9000 else None
            point = {"at": stamp}
            results = []
            for protocol, probe in probes.items():
                error, elapsed = probe.result()
                point[protocol.lower() + "Ms"] = elapsed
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
            point["echo"] = small.result()
            point["df"] = large.result() if large else None
            echo_ms = point["echo"]
            results.append("RTT=" + (str(echo_ms) + " мс" if isinstance(echo_ms, (int, float))
                                     else "таймаут" if echo_ms == "timeout" else "н/д"))
            for protocol in ("DNS", "HTTPS"):
                duration = point[protocol.lower() + "Ms"]
                if duration is not None:
                    results.append(f"{protocol} {duration} мс")
            print(f"{utc(stamp)}  " + "  ".join(results), flush=True)
            time.sleep(max(0, min(deadline, next_sample) - time.monotonic()))
            current = snapshot_link(interface)
            tick = time.monotonic()
            if current and current["index"] == index:
                point.update(rates(previous, current, tick - last_tick))
            previous, last_tick = current, tick
            points.append(point)
            if current and current["index"] == index and current["mtu"] != mtu:
                # The window has one MTU field. Retain RTT/rates but never
                # attribute an earlier size's DF reply to the new size.
                mtu = current["mtu"]
                for sample_point in points:
                    sample_point["df"] = None
    record = {"quality": summarize(points, mtu), "start": start, "end": time.time(), "interface": interface, "session": session,
              "checks": checks, "handshake": latest_handshake(interface)}
    write_history(path, record)
    print_record(record)
    return int(any(stats["incidents"] for stats in checks.values()))


def main(args):
    mode, *values = args
    if mode == "mtu-confirm":
        interface, index, size = values
        for _ in range(2):
            if not isinstance(echo(interface, int(index), int(size), timeout=0.5), (int, float)):
                return 1
    elif mode == "mtu":
        interface, index, limit = values
        print(*adaptive_mtu(interface, int(index), int(limit)))
    elif mode == "explain":
        explain(*values)
    elif mode == "diff":
        diff(*values)
    elif mode == "snapshot":
        snapshot(*values)
    elif mode == "probe-isp":
        data = isp.request(*values)
        if any(route["checking"] or not route["checks"] for route in data):
            raise ValueError("Проверка ISP уже выполняется")
        for route in data:
            check = route["checks"][0]
            result = f'{check["ip"]} · {check["ms"]} мс' if check["ip"] else "Ошибка проверки HTTPS"
            label = f'ISP #{route["number"]}'
            if route["name"] != label:
                label += ' · ' + route["name"]
            print(f'{label} · {result}')
        return int(any(not row["checks"][0]["ip"] for row in data))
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
