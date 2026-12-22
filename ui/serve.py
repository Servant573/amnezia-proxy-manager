"""Serve the built gateway UI, snapshots and offline config checks on loopback."""
import argparse
import base64
import hmac
import ipaddress
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
from pathlib import Path
import re
import secrets
import subprocess
import threading
from monitor import Monitor
from tempfile import NamedTemporaryFile

from gateway_apply import APM, PENDING, UI_ROOT, ApplyError, GatewayApply, config_hash, private_read


LOOPBACK = "127.0.0.1"
MAX_CONFIG_REQUEST = 256 * 1024


def ingress_defaults(previous, candidate):
    """Preserve local settings only for the corresponding gateway interfaces."""
    keep = {b"GATEWAY_INGRESS_IF", b"GATEWAY_INGRESS_CONFIG", b"GATEWAY_INGRESS_HOST", b"BLOCK_IPV6"}
    tunnel = {b"WG_MTU", b"VPN_CONNECT_TIMEOUT", b"PERSISTENTKEEPALIVE"}

    def settings(data):
        result = {}
        for line in data.splitlines():
            key, sep, value = line.partition(b"=")
            if sep and key.strip() in keep | tunnel | {b"WG_INTERFACE"}:
                result[key.strip()] = value.strip()
        return result

    old, new = settings(previous), settings(candidate)
    iface = b"GATEWAY_INGRESS_IF"
    if iface not in old or old[iface].strip(b"'\"") != new.get(iface, b"").strip(b"'\""):
        return b""
    if b"WG_INTERFACE" in new and old.get(b"WG_INTERFACE", b"").strip(b"'\"") == new[b"WG_INTERFACE"].strip(b"'\""):
        keep.update(tunnel)
    missing = [k + b"=" + v for k, v in old.items() if k in keep and k not in new]
    return b"\n" + b"\n".join(missing) + b"\n" if missing else b""


def validate_preview(config):
    with NamedTemporaryFile(prefix="apm-preview-", suffix=".conf") as temporary:
        temporary.write(config)
        temporary.flush()
        result = subprocess.run(
            [str(APM), "--config", temporary.name, "config", "validate"],
            capture_output=True, encoding="utf-8", errors="replace", timeout=10,
        )
    if result.returncode == 0:
        return {"valid": True, "message": "Конфиг корректен по версии APM."}
    errors = [line.split(" [ERR]", 1)[1].strip()
              for line in result.stdout.splitlines() if " [ERR]" in line]
    return {"valid": False, "message": errors[-1] if errors else "APM отклонил конфиг."}


def route_preview(config):
    with NamedTemporaryFile(prefix="apm-routes-", suffix=".conf") as temporary:
        temporary.write(config)
        temporary.flush()
        try:
            result = subprocess.run([str(APM), "--config", temporary.name, "gateway", "diff"],
                                    capture_output=True, check=True, timeout=12)
            return json.loads(result.stdout)
        except (ValueError, subprocess.SubprocessError) as error:
            raise ApplyError("Сравнение недоступно. Проверьте активные правила шлюза и повторите проверку.") from error


def build_server(args=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, help="конфиг APM")
    parser.add_argument("--port", type=int, default=4174)
    parser.add_argument("--apply-token-file", type=Path, help="пароль панели для применения конфигов и управления устройствами")
    parser.add_argument("--monitor", action="store_true", help="проверять исходящий VPN и ISP каждую минуту")
    options = parser.parse_args(args)
    dist = UI_ROOT / "dist"
    index = dist / "index.html"
    if not index.is_file() or not (dist / "assets").is_dir():
        parser.error("Соберите панель командой make ui-build или используйте релизный архив.")
    command = [str(APM)]
    if options.config:
        command.extend(["--config", str(options.config.resolve())])
    devices = [*command, "devices"]
    apply = None
    credentials = b""
    signing_key = secrets.token_bytes(32)
    if options.apply_token_file:
        if not options.config:
            parser.error("Для применения укажите явный путь --config.")
        try:
            token = private_read(options.apply_token_file).strip()
            if not re.fullmatch(rb"[A-Za-z0-9_-]{32,128}", token):
                raise ApplyError("В файле должен быть случайный URL-safe пароль длиной от 32 символов.")
            if options.apply_token_file.resolve() == options.config.resolve():
                raise ApplyError("Выберите отдельный файл для пароля панели.")
            apply = GatewayApply(options.config)
        except (ApplyError, OSError) as error:
            parser.error(str(error))
        credentials = b"Basic " + base64.b64encode(b"apm:" + token)

    monitor = Monitor(command, apply, options.monitor)

    def ticket_for(data, revision, preview):
        fingerprint = config_hash(json.dumps(preview, sort_keys=True).encode())
        return hmac.digest(signing_key, (revision + config_hash(data) + fingerprint).encode(), "sha256").hex()

    class Handler(BaseHTTPRequestHandler):
        def respond(self, status, content_type, body):
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("X-Frame-Options", "DENY")
            self.end_headers()
            self.wfile.write(body)

        def local_host(self):
            return re.fullmatch(r"(?:127\.0\.0\.1|localhost)(?::[0-9]{1,5})?", self.headers.get("Host", ""))

        def respond_json(self, status, value):
            self.respond(status, "application/json", json.dumps(value).encode())

        def authorized(self):
            if apply is None or hmac.compare_digest(self.headers.get("Authorization", "").encode(), credentials):
                return True
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="APM gateway"')
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return False

        def device_request(self, payload=None):
            if apply is None:
                self.respond_json(200, {"enabled": False})
                return
            try:
                with apply.lock():
                    if apply.state()["phase"] in PENDING | {"rollback_failed"}:
                        raise ApplyError("Дождитесь окончания пробного применения конфигурации.")
                    result = subprocess.run(
                        [*devices, "--json" if payload is None else "--request"],
                        input=json.dumps(payload).encode(), capture_output=True, timeout=30)
                response = json.loads(result.stdout)
                self.respond_json(409 if result.returncode else 200, response)
            except ApplyError as error:
                self.respond_json(409, {"message": str(error)})
            except (OSError, ValueError, subprocess.SubprocessError):
                self.respond_json(503, {"message": "Проверьте конфиг шлюза и права панели командой apm devices."})

        def do_POST(self):
            if not self.local_host() or self.headers.get("Origin") != "http://" + self.headers["Host"]:
                self.send_error(403)
                return
            if not self.authorized():
                return
            if self.path not in {"/api/config/validate", "/api/gateway/explain"} and (
                    apply is None or self.path not in {"/api/config/apply", "/api/config/decision", "/api/devices", "/api/diagnostics"}):
                self.send_error(404)
                return
            if self.headers.get_content_type() != "application/json":
                self.send_error(415)
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self.send_error(400)
                return
            if not 0 < length <= MAX_CONFIG_REQUEST:
                self.send_error(413 if length > MAX_CONFIG_REQUEST else 400)
                return
            self.connection.settimeout(8)
            try:
                payload = json.loads(self.rfile.read(length))
            except (ValueError, RecursionError):
                self.send_error(400)
                return
            except TimeoutError:
                self.send_error(408)
                return
            if not isinstance(payload, dict):
                self.send_error(400)
                return
            if self.path == "/api/gateway/explain":
                address = payload.get("address")
                if not isinstance(address, str) or set(payload) != {"address"}:
                    self.send_error(400)
                    return
                try:
                    ipaddress.IPv4Address(address)
                except ValueError:
                    self.respond_json(400, {"message": "Введите один IPv4-адрес."})
                    return
                try:
                    result = subprocess.run([*command, "gateway", "explain", address, "--json"],
                                            check=True, capture_output=True, timeout=10)
                    self.respond_json(200, json.loads(result.stdout))
                except (OSError, ValueError, subprocess.SubprocessError):
                    self.respond_json(409, {"message": "Не удалось подтвердить действующие правила шлюза."})
                return
            if self.path == "/api/diagnostics":
                try:
                    if "isp" in payload:
                        number = payload["isp"]
                        if type(number) is not int or not 1 <= number <= 32:
                            self.send_error(400)
                            return
                        monitor.measure_isp(number)
                    else:
                        monitor.measure()
                    self.respond_json(200, {"ok": True})
                except ApplyError as error:
                    self.respond_json(409, {"message": str(error)})
                return
            if self.path == "/api/devices":
                if (payload.get("action") not in ("create", "adopt", "rename", "pause", "resume", "revoke")
                        or not isinstance(payload.get("revision"), str)
                        or not all(isinstance(payload.get(k, ""), str) for k in ("name", "target"))):
                    self.send_error(400)
                    return
                self.device_request(payload)
                return
            if self.path == "/api/config/decision":
                decision, trial = payload.get("decision"), payload.get("id")
                if decision not in ("keep", "rollback") or not isinstance(trial, str):
                    self.send_error(400)
                    return
                try:
                    apply.decide(trial, decision)
                    self.respond_json(200, apply.public_state())
                except ApplyError as error:
                    self.respond_json(409, {"message": str(error)})
                except (OSError, ValueError):
                    self.send_error(503)
                return
            config = payload.get("config")
            if not isinstance(config, str) or not config.strip() or "\0" in config:
                self.send_error(400)
                return
            try:
                data = config.encode()
            except UnicodeError:
                self.send_error(400)
                return
            try:
                if self.path == "/api/config/apply":
                    revision = config_hash(private_read(apply.config))
                    ticket = payload.get("ticket")
                    if not isinstance(ticket, str) or not hmac.compare_digest(
                            ticket.encode(), ticket_for(data, revision, route_preview(data)).encode()):
                        raise ApplyError("Повторите проверку черновика перед применением.")
                    self.respond_json(202, apply.enqueue(data, revision))
                    return
                # Bind the successful validation to both the draft and the active revision.
                previous = private_read(apply.config) if apply else b""
                extra = ingress_defaults(previous, data)
                result = validate_preview(data + extra)
                if apply and result["valid"]:
                    result["ingressDefaults"] = extra.decode()
                    try:
                        preview = route_preview(data + extra)
                    except ApplyError as error:
                        result["previewError"] = str(error)
                    else:
                        result["routes"] = preview
                        result["ticket"] = ticket_for(data + extra, config_hash(previous), preview)
            except ApplyError as error:
                self.respond_json(409, {"message": str(error)})
                return
            except (OSError, subprocess.SubprocessError) as error:
                self.log_error("Ошибка операции с конфигом (%s)", type(error).__name__)
                self.send_error(503)
                return
            self.respond_json(200, result)

        def do_GET(self):
            if not self.local_host():
                self.send_error(403)
                return
            if not self.authorized():
                return
            if self.path == "/api/config/apply":
                try:
                    self.respond_json(200, apply.public_state() if apply else {"enabled": False})
                except (ApplyError, OSError, ValueError):
                    self.send_error(503)
                return
            if self.path == "/api/devices":
                self.device_request()
                return
            if self.path == "/api/gateway":
                try:
                    payload = monitor.snapshot()
                except (OSError, ValueError, subprocess.SubprocessError) as error:
                    self.log_error("Ошибка gateway snapshot (%s)", type(error).__name__)
                    self.respond_json(503, {"error": "Не удалось получить состояние APM"})
                    return
                self.respond_json(200, payload)
                return
            request_path = self.path.split("?", 1)[0]
            if request_path in {"/", "/index.html"}:
                path = index
            elif re.fullmatch(r"/assets/[\w.-]+\.(?:js|css)", request_path):
                path = dist / request_path[1:]
            else:
                self.send_error(404)
                return
            if path.is_symlink() or not path.is_file():
                self.send_error(404)
                return
            content_type = mimetypes.guess_type(path)[0] or "application/octet-stream"
            self.respond(200, content_type, path.read_bytes())

    server = ThreadingHTTPServer((LOOPBACK, options.port), Handler)
    server.monitor = monitor
    return server


def main():
    with build_server() as server:
        print(f"APM UI: http://{LOOPBACK}:{server.server_port}/", flush=True)
        stop = threading.Event()
        if server.monitor.automatic:
            threading.Thread(target=server.monitor.schedule, args=(stop,), daemon=True).start()
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            stop.set()


if __name__ == "__main__":
    main()
