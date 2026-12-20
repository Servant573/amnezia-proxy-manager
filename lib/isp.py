"""Transparent IPv4 TCP relay for APM gateway ISP routes (Linux)."""
import asyncio
import base64
import ctypes
import ipaddress
import json
import os
import re
import signal
import socket
import ssl
import struct
import time
import sys


class RouteError(ValueError):
    """Safe to display in the CLI and the config preview."""


def parse_routes(raw):
    routes = json.loads(raw)
    if not isinstance(routes, list) or not 1 <= len(routes) <= 32:
        raise RouteError("Укажите от 1 до 32 маршрутов ISP")
    ranges = []
    for i, route in enumerate(routes, 1):
        if not isinstance(route, dict) or set(route) - {"host", "port", "protocol", "cidrs", "user", "password", "name"}:
            raise RouteError(f"Проверьте поля маршрута ISP #{i}")
        name = route.get("name", f"ISP #{i}")
        if not isinstance(name, str) or not name.strip() or len(name) > 60 or not name.isprintable():
            raise RouteError(f"Проверьте название ISP #{i}")
        route["name"] = name
        host, port = route.get("host"), route.get("port")
        if route.get("protocol") not in ("HTTP", "SOCKS5"):
            raise RouteError(f"Для ISP #{i} выберите HTTP или SOCKS5")
        if not isinstance(host, str) or len(host) > 253 or not all(
                re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", part)
                for part in host.split(".")):
            raise RouteError(f"Проверьте адрес прокси ISP #{i}")
        if re.fullmatch(r"[0-9.]+", host):
            try:
                ipaddress.IPv4Address(host)
            except ValueError:
                raise RouteError(f"Проверьте IPv4 прокси ISP #{i}") from None
        if type(port) is not int or not 1 <= port <= 65535:
            raise RouteError(f"Проверьте порт ISP #{i}")
        user, password = route.get("user", ""), route.get("password", "")
        if (not isinstance(user, str) or not isinstance(password, str) or bool(user) != bool(password)
                or ":" in user or max(len(user.encode()), len(password.encode())) > 255):
            raise RouteError(f"Проверьте логин и пароль ISP #{i}")
        try:
            networks = [ipaddress.IPv4Network(item) for item in route.get("cidrs", "").replace(",", " ").split()]
            if not networks:
                raise ValueError
        except (ValueError, AttributeError):
            raise RouteError(f"Проверьте список IPv4/CIDR для ISP #{i}") from None
        route["cidrs"] = list(ipaddress.collapse_addresses(networks))
        ranges.extend((net.network_address, net.broadcast_address, i) for net in route["cidrs"])
    ranges.sort()
    for left, right in zip(ranges, ranges[1:]):
        if left[1] >= right[0]:
            raise RouteError(f"Списки ISP #{left[2]} и ISP #{right[2]} пересекаются на адресе {right[0]}")
    return routes


async def negotiate(reader, writer, route, ip, port):
    user = route.get("user", "").encode()
    password = route.get("password", "").encode()
    if route["protocol"] == "HTTP":
        target = f"{ip}:{port}"
        request = f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n".encode()
        if user:
            request += b"Proxy-Authorization: Basic " + base64.b64encode(user + b":" + password) + b"\r\n"
        writer.write(request + b"\r\n")
        header = await reader.readuntil(b"\r\n\r\n")
        if not re.match(rb"HTTP/1\.[01] 2[0-9]{2}[ \r]", header):
            raise ConnectionError
        return

    method = 2 if user else 0
    writer.write(bytes([5, 1, method]))
    if await reader.readexactly(2) != bytes([5, method]):
        raise ConnectionError
    if user:
        writer.write(bytes([1, len(user)]) + user + bytes([len(password)]) + password)
        if await reader.readexactly(2) != b"\x01\x00":
            raise ConnectionError
    target = b"\x01" + ip.packed if isinstance(ip, ipaddress.IPv4Address) else bytes([3, len(ip)]) + ip.encode()
    writer.write(b"\x05\x01\x00" + target + struct.pack("!H", port))
    response = await reader.readexactly(4)
    if response[:3] != b"\x05\x00\x00":
        raise ConnectionError
    size = {1: 4, 4: 16}.get(response[3])
    if response[3] == 3:
        size = (await reader.readexactly(1))[0]
    if not size:
        raise ConnectionError
    await reader.readexactly(size + 2)


async def connect(route, wan, destination, port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    writer = None
    try:
        sock.setblocking(False)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, wan)
        await asyncio.get_running_loop().sock_connect(sock, (route["host"], route["port"]))
        reader, writer = await asyncio.open_connection(sock=sock)
        await negotiate(reader, writer, route, destination, port)
        return reader, writer
    except BaseException:
        if writer:
            writer.close()
        else:
            sock.close()
        raise


def counters(route, number):
    # Explicit public fields only. Never hand the route object to the panel.
    return dict(number=number, name=route["name"], protocol=route["protocol"], prefixes=len(route["cidrs"]),
                started=time.time(), rx=0, tx=0, active=0, connected=0, failed=0,
                lastConnected=None, lastFailed=None, checking=False, checks=[])


async def pump(reader, writer, stats, direction):
    while chunk := await reader.read(65536):
        writer.write(chunk)
        await writer.drain()
        stats[direction] += len(chunk)
    writer.write_eof()


async def relay(client, downstream, routes, wan):
    upstream = stats = None
    tasks = []
    try:
        # SO_ORIGINAL_DST returns sockaddr_in before nft redirect.
        original = downstream.get_extra_info("socket").getsockopt(socket.SOL_IP, 80, 16)
        port, packed = struct.unpack_from("!H4s", original, 2)
        ip = ipaddress.IPv4Address(packed)
        route = next((r for r in routes if any(ip in net for net in r["cidrs"])), None)
        if not route:
            return
        stats = route["stats"]
        remote, upstream = await asyncio.wait_for(connect(route, wan, ip, port), 12)
        stats["active"] += 1
        stats["connected"] += 1
        stats["lastConnected"] = time.time()
        tasks = [asyncio.create_task(pump(client, upstream, stats, "tx")),
                 asyncio.create_task(pump(remote, downstream, stats, "rx"))]
        await asyncio.gather(*tasks)
    except (OSError, EOFError, asyncio.TimeoutError, asyncio.LimitOverrunError):
        # Only count setup failures, not client disconnects after negotiation.
        if stats and not upstream:
            stats["failed"] += 1
            stats["lastFailed"] = time.time()
    finally:
        for task in tasks:
            task.cancel()
        downstream.close()
        if upstream:
            stats["active"] -= 1
            upstream.close()


async def exit_ip(route, wan, context):
    host = "api.ipify.org"
    reader, writer = await connect(route, wan, host, 443)
    try:
        await writer.start_tls(context, server_hostname=host)
        writer.write(b"GET / HTTP/1.0\r\nHost: api.ipify.org\r\nConnection: close\r\n\r\n")
        header = await reader.readuntil(b"\r\n\r\n")
        if not re.match(rb"HTTP/1\.[01] 200 ", header):
            raise ValueError
        # HTTP/1.0 with Connection: close. Bound the response even on a bad endpoint.
        try:
            await reader.readexactly(64)
        except asyncio.IncompleteReadError as body:
            return str(ipaddress.IPv4Address(body.partial.strip().decode("ascii")))
        raise ValueError
    finally:
        writer.close()


async def check_route(route, wan, context, limit):
    stats = route["stats"]
    if stats["checking"]:
        return
    stats["checking"] = True
    try:
        async with limit:
            start = time.monotonic()
            try:
                address = await asyncio.wait_for(exit_ip(route, wan, context), 9)
                result = dict(ip=address, ms=round((time.monotonic() - start) * 1000))
            except (OSError, EOFError, ValueError, asyncio.TimeoutError, asyncio.LimitOverrunError):
                result = dict(ip=None, ms=None)
            stats["checks"].insert(0, dict(at=time.time(), **result))
            del stats["checks"][10:]
    finally:
        stats["checking"] = False


def control_address(session):
    return "\0apm-isp-" + session


def same_user(sock):
    return struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1] == os.geteuid()


def request(session, action="stats"):
    if action != "stats" and not hasattr(asyncio.StreamWriter, "start_tls"):
        raise ValueError("Для проверки ISP требуется Python 3.11+")
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(2 if action == "stats" else 45)
        sock.connect(control_address(session))
        if not same_user(sock):
            raise PermissionError
        sock.sendall((action + "\n").encode())
        with sock.makefile("rb") as stream:
            return json.loads(stream.readline(131072))


async def serve(routes, ingress, wan, parent, session):
    # PR_SET_PDEATHSIG also closes established flows if the manager is killed.
    if ctypes.CDLL(None).prctl(1, signal.SIGTERM, 0, 0, 0) or os.getppid() != int(parent):
        raise SystemExit(1)
    wan = wan.encode() + b"\0"
    for number, route in enumerate(routes, 1):
        route["stats"] = counters(route, number)
    context = ssl.create_default_context()
    limit = asyncio.Semaphore(8)

    async def control(reader, writer):
        try:
            if not same_user(writer.get_extra_info("socket")):
                return
            action = (await asyncio.wait_for(reader.readline(), 2)).strip()
            if action == b"stats":
                selected = routes
            else:
                selected = [r for r in routes if action in (b"all", str(r["stats"]["number"]).encode())]
                if not selected or not hasattr(asyncio.StreamWriter, "start_tls"):
                    return
                await asyncio.gather(*(check_route(r, wan, context, limit) for r in selected))
            writer.write(json.dumps([r["stats"] for r in selected]).encode() + b"\n")
            await writer.drain()
        except (OSError, asyncio.TimeoutError):
            pass
        finally:
            writer.close()

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, ingress.encode() + b"\0")
    sock.bind(("0.0.0.0", 0))
    server = await asyncio.start_server(lambda r, w: relay(r, w, routes, wan), sock=sock)
    monitor = await asyncio.start_unix_server(control, control_address(session))
    print(sock.getsockname()[1], flush=True)
    async with server, monitor:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        rules = parse_routes(sys.stdin.read())
    except RouteError as error:
        print(error)
        sys.exit(1)
    except (ValueError, RecursionError):
        print("Проверьте JSON в GATEWAY_ISP_ROUTES")
        sys.exit(1)
    if len(sys.argv) == 1:
        for rule in rules:
            print(",".join(map(str, rule["cidrs"])))
    else:
        asyncio.run(serve(rules, *sys.argv[1:]))
