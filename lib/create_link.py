"""Manage AmneziaWG client profiles on the gateway."""
import base64
from datetime import datetime, timezone
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zlib

PARAMS = """Jc Jmin Jmax S1 S2 S3 S4 H1 H2 H3 H4 I1 I2 I3 I4 I5""".split()
AWG31 = """HeaderProtectionKey ContentPaddingAddition RandomTrailers DisableCookies
RekeyAfterTime RekeyTimeout RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts""".split()
MARKER = "# APM device: "


def run(*args, secret=None):
    try:
        return subprocess.run(args, input=secret, capture_output=True, check=True,
                              text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeError(f"Ошибка {args[0]} {args[1]}. Проверьте интерфейс и права доступа.") from error


def fields(block):
    result = {}
    for line in block.splitlines():
        key, sep, value = line.partition("#")[0].partition("=")
        if sep:
            result.setdefault(key.strip().lower(), []).append(value.strip())
    return {key: ", ".join(values) for key, values in result.items()}


def addresses(value):
    return [ipaddress.ip_interface(item.strip()) for item in value.split(",") if item.strip()]


def allocate(local, used, live):
    server = next((a for a in local if a.version == 4), None)
    if not server or server.network.prefixlen >= 31:
        raise RuntimeError("Входящему интерфейсу нужна IPv4-подсеть со свободными адресами.")
    v6 = next((a for a in local if a.version == 6), None)
    occupied = {a.ip for a in live} | {a.ip for a in used}
    if any(a.network.num_addresses != 1 for a in used):
        raise RuntimeError("Для автоматической выдачи нужны отдельные адреса /32 и /128 у всех пиров.")
    for offset, ip in enumerate(server.network.hosts(), 1):
        if ip in occupied:
            continue
        result = [str(ip) + "/32"]
        if v6:
            if offset >= v6.network.num_addresses:
                break
            if v6.network[offset] in occupied:
                continue
            result.append(str(v6.network[offset]) + "/128")
        return server.network, result
    raise RuntimeError("В подсети входящего VPN нет свободных адресов.")


def profile(name, host, port, mtu, subnet, ips, interface, server, private, public, psk):
    params = {k: interface[k.lower()] for k in PARAMS + AWG31 if k.lower() in interface}
    version = "3.1" if any(k in params for k in AWG31) else "2"
    address = ", ".join(ips)
    routes = ["0.0.0.0/0", "::/0"]
    dns = ["1.1.1.1", "1.0.0.1"]
    lines = ["[Interface]", "PrivateKey = " + private, "Address = " + address,
             "DNS = " + ", ".join(dns), f"MTU = {mtu}"]
    lines.extend(f"{k} = {v}" for k, v in params.items())
    lines.extend(["", "[Peer]", "PublicKey = " + server, "PresharedKey = " + psk,
                  f"Endpoint = {host}:{port}", "AllowedIPs = " + ", ".join(routes),
                  "PersistentKeepalive = 25", ""])
    client = dict(params, config="\n".join(lines), hostName=host, port=port, transport_proto="udp",
                  client_ip=address, client_priv_key=private, client_pub_key=public, clientId=public,
                  server_pub_key=server, psk_key=psk, allowed_ips=routes, mtu=str(mtu),
                  persistent_keep_alive="25", isObfuscationEnabled=True)
    awg = dict(params, port=str(port), transport_proto="udp", protocol_version=version,
               subnet_address=str(subnet.network_address), subnet_cidr=str(subnet.prefixlen),
               isThirdPartyConfig=True, last_config=json.dumps(client, separators=(",", ":")))
    container = "amnezia-awg2"
    payload = dict(containers=[dict(container=container, awg=awg)], defaultContainer=container,
                   hostName=host, description=name, dns1=dns[0], dns2=dns[1])
    raw = json.dumps(payload, separators=(",", ":")).encode()
    packed = len(raw).to_bytes(4, "big") + zlib.compress(raw)
    return "vpn://" + base64.urlsafe_b64encode(packed).decode().rstrip("=")


def public_host(wan):
    info = json.loads(run("ip", "-j", "-4", "addr", "show", "dev", wan))[0]
    hosts = [a["local"] for a in info["addr_info"] if ipaddress.ip_address(a["local"]).is_global]
    if len(hosts) != 1:
        raise RuntimeError("Укажите GATEWAY_INGRESS_HOST в конфиге APM (IPv4 или домен VPS1).")
    return hosts[0]


def replace_config(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def update_peer(path, original, updated, iface, key, *args, secret=None):
    if path.read_bytes() != original:
        raise RuntimeError("Входящий конфиг изменился во время операции.")
    replace_config(path, updated)
    try:
        run("awg", "set", iface, "peer", key, *args, secret=secret)
    except RuntimeError:
        replace_config(path, original)
        raise


def traffic(value):
    size = int(value)
    for unit in ("Б", "КиБ", "МиБ", "ГиБ", "ТиБ"):
        if size < 1024 or unit == "ТиБ":
            return f"{size} Б" if unit == "Б" else f"{size:.1f} {unit}"
        size /= 1024


def show_devices(iface, peers, names):
    if not peers:
        print("Устройств нет.")
        return
    stamps = dict(line.split() for line in run("awg", "show", iface, "latest-handshakes").splitlines())
    totals = {key: (rx, tx) for key, rx, tx in
              (line.split() for line in run("awg", "show", iface, "transfer").splitlines())}
    rows = [("Устройство", "Адреса", "Handshake (UTC)", "RX шлюза", "TX шлюза")]
    for key, ips in peers.items():
        stamp = int(stamps[key])
        seen = datetime.fromtimestamp(stamp, timezone.utc).strftime("%Y-%m-%d %H:%M:%S") if stamp else "никогда"
        rx, tx = totals[key]
        addresses_text = ", ".join(str(a.ip) if a.network.num_addresses == 1 else str(a)
                                   for a in sorted(ips, key=lambda a: (a.version, int(a.ip))))
        rows.append((names.get(key, "[вручную]"), addresses_text or "—", seen, traffic(rx), traffic(tx)))
    widths = [max(map(len, column)) for column in zip(*rows)]
    for row in rows:
        print("  ".join(value.ljust(width) for value, width in zip(row, widths)).rstrip())


def manage(action, name, iface, path, wan, host):
    original = path.read_bytes()
    text = original.decode()
    blocks = re.split(r"(?im)(?=^[ \t]*\[Peer\][ \t]*(?:#.*)?\r?$)", text)
    interface = fields(blocks[0])
    if action != "devices" and interface.get("saveconfig", "false").lower() != "false":
        raise RuntimeError("Отключите SaveConfig для сохранения имён устройств.")
    peers = {}
    names = {}
    for block in blocks[1:]:
        data = fields(block)
        key = data.get("publickey")
        if not key or key in peers:
            raise RuntimeError("Проверьте секции Peer во входящем конфиге.")
        lines = block.splitlines()
        if len(lines) > 1 and lines[1].startswith(MARKER):
            label = lines[1][len(MARKER):].strip()
            if not re.fullmatch(r"[\w .()+-]{1,48}", label):
                raise RuntimeError("Некорректное имя устройства в конфиге.")
            names[key] = label
        peers[key] = set(addresses(data.get("allowedips", "")))
    active = {}
    for line in run("awg", "show", iface, "allowed-ips").splitlines():
        key, raw = line.split(maxsplit=1)
        active[key] = set(addresses(",".join(raw.replace(",", " ").split()) if raw != "(none)" else ""))
    if peers != active:
        raise RuntimeError("Пиры в файле и на интерфейсе различаются. Сверьте входящий конфиг.")
    if action == "devices":
        show_devices(iface, peers, names)
        return
    server = run("awg", "show", iface, "public-key")
    if not interface.get("privatekey") or run("awg", "pubkey", secret=interface["privatekey"] + "\n") != server:
        raise RuntimeError("Ключ входящего интерфейса не совпадает с файлом.")
    matches = [key for key, label in names.items() if label.casefold() == name.casefold()]
    if action == "revoke":
        if len(matches) != 1:
            raise RuntimeError("Нужно ровно одно устройство APM с таким именем.")
        key = matches[0]
        index = list(peers).index(key) + 1
        # Keep comments belonging to the next peer, including manual annotations.
        lines = blocks[index].splitlines(keepends=True)
        blocks[index] = "".join(line for line in lines[2:] if line.lstrip().startswith("#"))
        update_peer(path, original, "".join(blocks).encode(), iface, key, "remove")
        print(f"Доступ отозван для устройства «{names[key]}».")
        return
    if action != "create":
        raise RuntimeError("Неизвестная команда.")
    if matches:
        raise RuntimeError("Такое имя устройства уже используется.")
    issue(name, iface, path, host, wan, interface, peers, original, server)


def issue(name, iface, path, host, wan, interface, peers, original, server):
    try:
        import qrcode
    except ImportError:
        sys.exit("Для QR-кода установите python3-qrcode на VPS1.")
    host = host or public_host(wan)
    if re.fullmatch(r"[0-9.]+", host):
        try:
            ipaddress.IPv4Address(host)
        except ValueError:
            raise RuntimeError("Некорректный IPv4 в GATEWAY_INGRESS_HOST.")
    elif len(host) > 253 or not all(re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", label)
                                    for label in host.split(".")):
        raise RuntimeError("GATEWAY_INGRESS_HOST должен содержать IPv4 или домен без порта.")
    info = json.loads(run("ip", "-j", "addr", "show", "dev", iface))[0]
    local = addresses(interface.get("address", ""))
    live = {ipaddress.ip_interface(f"{a['local']}/{a['prefixlen']}") for a in info["addr_info"]}
    if "UP" not in info["flags"] or not set(local) <= live:
        raise RuntimeError("Проверьте состояние и адреса входящего интерфейса.")
    port = run("awg", "show", iface, "listen-port")
    if port == "0" or interface.get("listenport") != port:
        raise RuntimeError("Порт входящего интерфейса не совпадает с файлом.")
    subnet, ips = allocate(local, [ip for group in peers.values() for ip in group], live)
    private = run("awg", "genkey")
    key = run("awg", "pubkey", secret=private + "\n")
    psk = run("awg", "genpsk")
    link = profile(name, host, int(port), info["mtu"], subnet, ips, interface, server, private, key, psk)
    qr = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L)
    qr.add_data(link, optimize=0)
    try:
        qr.make()
    except qrcode.exceptions.DataOverflowError:
        raise RuntimeError("Профиль слишком большой для QR-кода.")
    block = (f"\n[Peer]\n{MARKER}{name}\nPublicKey = {key}\nPresharedKey = {psk}\n"
             f"AllowedIPs = {', '.join(ips)}\n")
    update_peer(path, original, original + block.encode(), iface, key,
                "preshared-key", "/dev/stdin", "allowed-ips", ",".join(ips), secret=psk + "\n")
    print(f"{name} · {', '.join(ips)}")
    print("Сохраните ссылку. Она и QR-код содержат приватный ключ устройства.")
    print(link)
    width = qr.modules_count + 2 * qr.border
    if sys.stdout.isatty() and os.get_terminal_size().columns < width:
        print(f"Для сканирования расширьте терминал до {width} столбцов или уменьшите шрифт.")
    qr.print_ascii(tty=sys.stdout.isatty(), invert=True)


def main(action, name, iface, wan, filename, host):
    name = name.strip()
    if action != "devices" and not re.fullmatch(r"[\w .()+-]{1,48}", name):
        raise RuntimeError("Укажите имя до 48 символов из букв, цифр, пробелов и знаков ._()+-")
    path = Path(filename)
    if not path.is_absolute() or path.name != iface + ".conf" or path.resolve() != path:
        raise RuntimeError("GATEWAY_INGRESS_CONFIG должен указывать на абсолютный путь к <интерфейс>.conf без ссылок.")
    directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        if (path.parent.stat().st_uid != os.getuid() or path.parent.stat().st_mode & 0o022
                or not path.is_file() or path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o077):
            raise RuntimeError(f"Проверьте владельца и права {path} (600) и его каталога.")
        manage(action, name, iface, path, wan, host)
    finally:
        os.close(directory)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (RuntimeError, OSError) as exc:
        sys.exit(str(exc))
    except (ValueError, KeyError):
        sys.exit("Проверьте формат конфига и адреса входящего интерфейса.")
