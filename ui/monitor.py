"""Bounded observations shared by panel tabs. Active probes always go through APM."""
from collections import deque
import json
import subprocess
import threading
import time

from gateway_apply import ApplyError, PENDING, config_hash, private_read


class Monitor:
    def __init__(self, command, apply, automatic):
        self.command = command
        self.apply = apply
        self.automatic = automatic
        self.lock = threading.Lock()
        self.probe_lock = threading.Lock()
        self.previous = None
        self.events = deque(maxlen=50)
        self.error = None

    def observe(self, snapshot):
        """Keep timestamps of observed transitions, never config contents."""
        with self.lock:
            stamp = snapshot["observedAt"]
            current = {
                "phase": snapshot["phase"],
                "policy": snapshot["policy"]["verified"],
                "route": snapshot["vpn"]["routeVerified"] if snapshot["vpn"]["interface"] else None,
            }
            if self.apply:
                try:
                    current["config"] = config_hash(private_read(self.apply.config))
                except (OSError, ApplyError):
                    current["config"] = None
            previous = self.previous
            if previous and stamp > previous[0]:
                old = previous[1]
                for key in current:
                    if current[key] == old[key]:
                        continue
                    if key == "config":
                        if not current[key] or not old[key]:
                            continue
                        message = "Изменён файл конфигурации APM"
                    elif key == "phase":
                        message = "Шлюз · " + current[key]
                    elif key == "policy":
                        message = "Правила подтверждены" if current[key] else "Правила не подтверждены"
                    else:
                        message = "VPN отключён" if current[key] is None else (
                            "Маршрут VPN подтверждён" if current[key] else "Маршрут VPN не подтверждён")
                    self.events.appendleft({"at": stamp, "message": message,
                                            "warning": current[key] is False})
            if not previous or stamp > previous[0]:
                self.previous = (stamp, current)
            snapshot["monitor"] = {"enabled": self.apply is not None, "automatic": self.automatic,
                                   "busy": self.probe_lock.locked(), "error": self.error,
                                   "events": list(self.events)}

    def snapshot(self):
        result = subprocess.run([*self.command, "gateway", "snapshot"], capture_output=True,
                                timeout=30, check=True)
        data = json.loads(result.stdout)
        self.observe(data)
        return data

    def measure(self):
        if not self.probe_lock.acquire(blocking=False):
            raise ApplyError("Замер уже выполняется.")
        try:
            if self.apply and self.apply.state()["phase"] in PENDING | {"rollback_failed"}:
                raise ApplyError("Сначала завершите применение конфигурации.")
            self.error = None
            result = subprocess.run([*self.command, "diagnose", "--watch", "12"],
                                    stdin=subprocess.DEVNULL, capture_output=True, timeout=40)
            # A completed window with DNS/HTTPS incidents also exits with status 1.
            if result.returncode not in (0, 1):
                self.error = "Замер не сохранён. Проверьте шлюз командой apm diagnose."
                raise ApplyError(self.error)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.error = "Ошибка запуска диагностики или превышено время ожидания."
            raise ApplyError(self.error) from error
        finally:
            self.probe_lock.release()

    def schedule(self, stop):
        while not stop.is_set():
            start = time.monotonic()
            try:
                status = self.snapshot()
                if status["phase"] == "ready" and status["vpn"]["routeVerified"] and not self.probe_lock.locked():
                    self.measure()
            except ApplyError as error:
                self.error = str(error)
            except (OSError, ValueError, subprocess.SubprocessError):
                self.error = "Не удалось получить состояние шлюза для автозамера."
            stop.wait(max(1, start + 60 - time.monotonic()))
