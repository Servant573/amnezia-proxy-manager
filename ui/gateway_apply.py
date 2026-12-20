"""Confirmed changes for the local apm-gateway.service."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
from contextlib import contextmanager
from tempfile import NamedTemporaryFile
import time
import uuid


UI_ROOT = Path(__file__).resolve().parent
APM = UI_ROOT.parent / "apm"
if not APM.is_file():
    APM = UI_ROOT.parent.parent / "apm"
SERVICE = "apm-gateway.service"
START_SECONDS = 150
CONFIRM_SECONDS = 90
PENDING = {"queued", "preflight", "applying", "awaiting", "rolling_back"}


class ApplyError(Exception):
    pass


def private_read(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or info.st_mode & 0o077):
            raise ApplyError("Используйте обычный файл владельца панели с правами 600.")
        return stream.read()


def atomic_write(path, data):
    with NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temp = Path(stream.name)
        try:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(temp, path)
            fd = os.open(path.parent, os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            temp.unlink(missing_ok=True)


def boot_id():
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def config_hash(data):
    return hashlib.sha256(data).hexdigest()


def command(args, timeout, failure):
    try:
        return subprocess.run(args, timeout=timeout, capture_output=True, check=True).stdout
    except (OSError, subprocess.SubprocessError) as error:
        raise ApplyError(failure) from error


class GatewayApply:
    def __init__(self, config):
        self.config = Path(config).absolute()
        parent = self.config.parent
        if parent.resolve() != parent or parent.stat().st_uid != os.getuid() or parent.stat().st_mode & 0o022:
            raise ApplyError("Каталог конфига должен принадлежать владельцу панели и запрещать запись другим пользователям.")
        private_read(self.config)
        self.directory = parent / ("." + self.config.name + ".apm-apply")
        self.directory.mkdir(mode=0o700, exist_ok=True)
        if self.directory.is_symlink() or self.directory.stat().st_uid != os.getuid() or self.directory.stat().st_mode & 0o077:
            raise ApplyError("Каталог пробного применения должен быть доступен только владельцу панели.")
        self.state_path = self.directory / "state.json"
        self.previous = self.directory / "previous.conf"
        self.candidate = self.directory / "candidate.conf"
        self.started_revision = self.directory / "started.sha256"

    @contextmanager
    def lock(self):
        fd = os.open(self.directory / "lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "r+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def state(self):
        try:
            return json.loads(private_read(self.state_path))
        except FileNotFoundError:
            return {"phase": "idle"}

    def save(self, state, **changes):
        state.update(changes)
        atomic_write(self.state_path, json.dumps(state).encode())

    def public_state(self):
        state = self.state()
        if state["phase"] == "queued" and time.time() - state["queuedAt"] > 30:
            with self.lock():
                state = self.state()
                if state["phase"] == "queued" and time.time() - state["queuedAt"] > 30:
                    self.finish(state, "rejected", "Процесс пробного применения не запустился.")
        server_time = time.time()
        deadline = state.get("deadline")
        if state.get("confirmUntil") is not None:
            deadline = server_time + (state["confirmUntil"] - time.monotonic())
        return {"enabled": True, "host": socket.gethostname(), "configPath": str(self.config),
                "backupPath": str(self.previous), "serverTime": server_time, "deadline": deadline,
                **{key: state[key] for key in ("id", "phase", "decision", "message") if key in state}}

    def apm(self, path, *args):
        return command([str(APM), "--config", str(path), *args], 20, "APM не подтвердил состояние или конфиг шлюза.")

    def controller(self, *args, timeout=10):
        return command(["systemctl", "--user", *args], timeout, "Не удалось выполнить операцию с " + SERVICE + ".")

    def managed(self):
        pid = self.controller("show", "--property=MainPID", "--value", SERVICE).strip()
        if not pid.isdigit() or pid == b"0":
            raise ApplyError("Сначала запустите " + SERVICE + " с выбранным конфигом.")
        try:
            args = Path("/proc/" + pid.decode() + "/cmdline").read_bytes().rstrip(b"\0").split(b"\0")
        except FileNotFoundError as error:
            raise ApplyError("Служба шлюза завершилась.") from error
        if (len(args) < 4 or Path(os.fsdecode(args[-4])).name != "amnezia-proxy"
                or args[-3:] != [b"--config", os.fsencode(self.config), b"start"]):
            raise ApplyError(SERVICE + " должен запускать APM с тем же явным путём --config.")

    def healthy(self):
        try:
            self.managed()
            if private_read(self.started_revision).decode() != config_hash(private_read(self.config)):
                return False
            status = json.loads(self.apm(self.config, "gateway", "snapshot"))
        except (ApplyError, OSError, ValueError):
            return False
        vpn = status["vpn"]
        return (status["version"] == 1 and status["phase"] == "ready" and status["policy"]["verified"]
                and all((status[name]["link"] or {}).get("up") for name in ("ingress", "wan"))
                and ("zapret2" not in vpn or vpn["zapret2"]["ready"])
                and (vpn["interface"] is None or (vpn["routeVerified"] and vpn["handshake"])))

    def launch(self, state):
        command(["systemd-run", "--user", "--quiet", "--collect", "--expand-environment=no",
                 "--unit=apm-ui-apply-" + uuid.uuid4().hex, "--property=Type=exec",
                 "--property=Restart=on-failure", "--property=RestartSec=2s",
                 sys.executable, str(Path(__file__).resolve()), "trial", str(self.config), state["id"]],
                15, "Не удалось запустить процесс пробного применения в systemd.")

    def enqueue(self, candidate, revision):
        with self.lock():
            state = self.state()
            if state["phase"] in PENDING | {"rollback_failed"}:
                raise ApplyError("Сначала завершите текущую операцию с конфигом.")
            previous = private_read(self.config)
            if config_hash(previous) != revision:
                raise ApplyError("Активный конфиг изменился. Повторите проверку черновика.")
            if candidate == previous:
                raise ApplyError("Этот конфиг уже записан на шлюзе.")
            # The worker does the full readiness check before any replacement.
            self.managed()
            atomic_write(self.previous, previous)
            atomic_write(self.candidate, candidate)
            state = {"id": uuid.uuid4().hex, "boot": boot_id(), "phase": "queued",
                     "old": revision, "new": config_hash(candidate), "queuedAt": time.time()}
            self.save(state)
            try:
                self.launch(state)
            except ApplyError as error:
                self.finish(state, "rejected", str(error))
                raise
        return self.public_state()

    def decide(self, trial_id, decision):
        with self.lock():
            state = self.state()
            if decision == "rollback" and state.get("id") == trial_id and state["phase"] == "rollback_failed":
                self.save(state, phase="rolling_back", decision="rollback", message="Повторяю восстановление.")
                try:
                    self.launch(state)
                except ApplyError as error:
                    self.finish(state, "rollback_failed", str(error))
                    raise
                return
            phases = {"awaiting"} if decision == "keep" else {"queued", "preflight", "applying", "awaiting"}
            if state.get("id") != trial_id or state["phase"] not in phases or state.get("decision"):
                raise ApplyError("Решение уже принято или пробное применение завершилось.")
            if decision == "keep":
                # An already-running worker from before the update may publish a wall-clock deadline.
                confirm_until = state.get("confirmUntil")
                if confirm_until is None:
                    expired = time.time() >= state["deadline"]
                else:
                    expired = time.monotonic() >= confirm_until
                if expired:
                    raise ApplyError("Время подтверждения истекло.")
            self.save(state, decision=decision)

    def finish(self, state, phase, message):
        self.save(state, phase=phase, deadline=None, confirmUntil=None, message=message)
        if phase != "rollback_failed":
            self.previous.unlink(missing_ok=True)
        self.candidate.unlink(missing_ok=True)

    def wait_ready(self, cancellable=False):
        deadline = time.monotonic() + START_SECONDS
        while time.monotonic() < deadline:
            if cancellable and self.state().get("decision") == "rollback":
                return False
            if self.healthy():
                return True
            time.sleep(2)
        return False

    def restore(self, state):
        revision = config_hash(private_read(self.config))
        if revision != state["old"]:
            previous = private_read(self.previous)
            if revision != state["new"] or config_hash(previous) != state["old"]:
                raise ApplyError("Файл конфига изменился во время пробного запуска. Проверьте резервную копию.")
            atomic_write(self.config, previous)

    def rollback(self, reason):
        with self.lock():
            state = self.state()
            self.save(state, phase="rolling_back", deadline=None, confirmUntil=None, message=reason)
        try:
            self.restore(state)
            # Stop the unit before cleaning up records left by a failed startup.
            self.controller("stop", SERVICE, timeout=110)
            command([str(APM), "--config", str(self.config), "stop"], 75, "APM не смог очистить состояние запуска.")
            self.controller("start", SERVICE, timeout=30)
            if not self.wait_ready():
                raise ApplyError("Прежний шлюз не подтвердил готовность.")
        except (ApplyError, OSError) as error:
            message = str(error) if isinstance(error, ApplyError) else "Не удалось восстановить файл конфига."
            with self.lock():
                self.finish(state, "rollback_failed", reason + " " + message)
            return
        with self.lock():
            self.finish(state, "rolled_back", reason + " Прежний конфиг восстановлен, шлюз снова готов.")

    def trial(self, trial_id):
        with self.lock():
            state = self.state()
            if state.get("id") != trial_id or state["phase"] not in PENDING:
                return
            preflight = state["phase"] in {"queued", "preflight"}
            if preflight:
                self.save(state, phase="preflight")
        if not preflight:
            self.rollback(state.get("message") or "Процесс пробного применения прервался.")
            return

        try:
            # Comparing the baseline firewall also checks both configs using APM.
            if self.apm(self.previous, "gateway", "firewall") != self.apm(self.candidate, "gateway", "firewall"):
                raise ApplyError("Смена входящего VPN-интерфейса требует отдельной настройки базового firewall.")
            if not self.healthy():
                raise ApplyError("Текущий шлюз не подтвердил готовность. Для отката нужна работающая конфигурация.")
            candidate = private_read(self.candidate)
            with self.lock():
                state = self.state()
                if state.get("decision") == "rollback":
                    self.finish(state, "rejected", "Применение отменено до перезапуска.")
                    return
                if config_hash(private_read(self.config)) != state["old"] or config_hash(candidate) != state["new"]:
                    raise ApplyError("Файлы изменились после проверки. Соберите конфиг заново.")
                self.save(state, phase="applying")
        except (ApplyError, OSError) as error:
            with self.lock():
                self.finish(self.state(), "rejected", str(error) if isinstance(error, ApplyError) else "Ошибка чтения конфигов.")
            return

        try:
            atomic_write(self.config, candidate)
            self.controller("restart", SERVICE, timeout=120)
            if not self.wait_ready(cancellable=True):
                reason = "Отмена из панели." if self.state().get("decision") == "rollback" else "Новый шлюз не подтвердил готовность."
                self.rollback(reason)
                return
        except (ApplyError, OSError):
            self.rollback("Запуск с новым конфигом завершился ошибкой.")
            return

        with self.lock():
            confirm_until = time.monotonic() + CONFIRM_SECONDS
            self.save(self.state(), phase="awaiting", confirmUntil=confirm_until)
        while True:
            ready = self.healthy()
            with self.lock():
                state = self.state()
                if state.get("decision") == "rollback":
                    reason = "Отмена из панели."
                elif not ready:
                    reason = "Шлюз потерял готовность во время проверки."
                elif state.get("decision") == "keep":
                    if config_hash(private_read(self.config)) == state["new"]:
                        self.finish(state, "kept", "Новый конфиг подтверждён.")
                        return
                    reason = "Активный конфиг изменился во время проверки."
                elif time.monotonic() >= confirm_until:
                    reason = "Время подтверждения истекло."
                else:
                    reason = ""
            if reason:
                self.rollback(reason)
                return
            time.sleep(1)

    def recover_after_boot(self):
        with self.lock():
            state = self.state()
            if state["phase"] in PENDING and state.get("boot") != boot_id():
                try:
                    self.restore(state)
                except (ApplyError, OSError):
                    self.finish(state, "rollback_failed", "После перезагрузки проверьте резервную копию конфига.")
                    raise
                self.finish(state, "rolled_back", "После перезагрузки восстановлен прежний файл конфига.")
            atomic_write(self.started_revision, config_hash(private_read(self.config)).encode())


if __name__ == "__main__":
    operation, path, *arguments = sys.argv[1:]
    apply = GatewayApply(path)
    if operation == "trial":
        apply.trial(*arguments)
    elif operation == "recover":
        apply.recover_after_boot()
    else:
        raise SystemExit(2)
