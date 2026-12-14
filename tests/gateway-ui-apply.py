#!/usr/bin/env python3
"""Exercise confirmed changes without restarting a real gateway."""
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ui"))
import gateway_apply as apply


OLD = b"GATEWAY_ON=on\nGATEWAY_DEFAULT_ACTION=block\n"
NEW = b"GATEWAY_ON=on\nGATEWAY_DEFAULT_ACTION=direct\n"


class TestGateway(apply.GatewayApply):
    restart_fails = False
    rollback_fails = False
    new_unhealthy = False
    changed_firewall = False

    def managed(self):
        pass

    def apm(self, path, *args):
        return b"different firewall" if self.changed_firewall and path == self.candidate else b"same firewall"

    def controller(self, operation, service, **options):
        if (operation == "restart" and self.restart_fails) or (operation == "start" and self.rollback_fails):
            raise apply.ApplyError("Test failure")

    def healthy(self):
        return self.config.read_bytes() != NEW or not self.new_unhealthy


class ConfirmedChanges(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "config"
        apply.atomic_write(path, OLD)
        self.gateway = TestGateway(path)
        for mock in (patch.object(apply, "command", return_value=b""), patch.object(apply, "START_SECONDS", 0.1)):
            mock.start()
            self.addCleanup(mock.stop)

    def enqueue(self):
        return self.gateway.enqueue(NEW, apply.config_hash(OLD))["id"]

    def phase(self):
        return self.gateway.public_state()["phase"]

    def trial_in_background(self, trial_id):
        worker = threading.Thread(target=self.gateway.trial, args=(trial_id,), daemon=True)
        worker.start()
        stop = time.monotonic() + 3
        while self.phase() != "awaiting" and time.monotonic() < stop:
            time.sleep(0.01)
        self.assertEqual(self.phase(), "awaiting")
        return worker

    def test_keep_only_after_readiness_and_concurrent_apply_refused(self):
        trial_id = self.enqueue()
        with self.assertRaises(apply.ApplyError):
            self.gateway.decide(trial_id, "keep")
        with self.assertRaises(apply.ApplyError):
            self.enqueue()
        worker = self.trial_in_background(trial_id)
        self.assertEqual(self.gateway.config.read_bytes(), NEW)
        self.assertEqual(self.gateway.previous.read_bytes(), OLD)
        self.gateway.decide(trial_id, "keep")
        worker.join(3)
        self.assertEqual(self.phase(), "kept")
        self.assertFalse(self.gateway.previous.exists())

    def test_manual_rollback(self):
        trial_id = self.enqueue()
        worker = self.trial_in_background(trial_id)
        self.gateway.decide(trial_id, "rollback")
        worker.join(3)
        self.assertEqual(self.phase(), "rolled_back")
        self.assertEqual(self.gateway.config.read_bytes(), OLD)

    def test_timeout_without_browser_restores_config(self):
        with patch.object(apply, "CONFIRM_SECONDS", 0):
            self.gateway.trial(self.enqueue())
        self.assertEqual(self.phase(), "rolled_back")
        self.assertEqual(self.gateway.config.read_bytes(), OLD)

    def test_keep_deadline_depends_on_when_confirmation_is_admitted(self):
        for elapsed, wall_shift, accepted in (
            (89.9, 0, True), (89.9, 15, True), (90, 0, False), (90.1, -15, False),
        ):
            with self.subTest(elapsed=elapsed, wall_shift=wall_shift):
                apply.atomic_write(self.gateway.config, OLD)
                trial_id = self.enqueue()
                clock = Mock()
                clock.monotonic.return_value = 0
                clock.time.return_value = 1000
                submitted = False

                def check_health():
                    nonlocal submitted
                    if self.gateway.state()["phase"] == "awaiting" and not submitted:
                        submitted = True
                        clock.monotonic.return_value = elapsed
                        clock.time.return_value = 1000 + elapsed + wall_shift
                        state = self.gateway.public_state()
                        self.assertAlmostEqual(state["deadline"] - state["serverTime"], 90 - elapsed)
                        if accepted:
                            self.gateway.decide(trial_id, "keep")
                        else:
                            with self.assertRaisesRegex(apply.ApplyError, "Время подтверждения истекло"):
                                self.gateway.decide(trial_id, "keep")
                        # The worker finishes checking health after the deadline.
                        clock.monotonic.return_value = 90.2
                    return True

                with patch.object(apply, "time", clock), patch.object(self.gateway, "healthy", side_effect=check_health):
                    self.gateway.trial(trial_id)
                self.assertTrue(submitted)
                self.assertEqual(self.phase(), "kept" if accepted else "rolled_back")
                self.assertEqual(self.gateway.config.read_bytes(), NEW if accepted else OLD)

    def test_startup_error_or_unready_gateway(self):
        for fault in ("restart_fails", "new_unhealthy"):
            setattr(self.gateway, fault, True)
            self.gateway.trial(self.enqueue())
            self.assertEqual(self.phase(), "rolled_back")
            self.assertEqual(self.gateway.config.read_bytes(), OLD)
            setattr(self.gateway, fault, False)

    def test_restore_failure_keeps_private_backup(self):
        self.gateway.restart_fails = self.gateway.rollback_fails = True
        trial_id = self.enqueue()
        self.gateway.trial(trial_id)
        self.assertEqual(self.phase(), "rollback_failed")
        self.assertEqual(self.gateway.previous.read_bytes(), OLD)
        self.assertEqual(self.gateway.previous.stat().st_mode & 0o777, 0o600)
        with self.assertRaises(apply.ApplyError):
            self.enqueue()
        self.gateway.rollback_fails = False
        self.gateway.decide(trial_id, "rollback")
        self.gateway.trial(trial_id)
        self.assertEqual(self.phase(), "rolled_back")

    def test_preflight_leaves_running_configuration_intact(self):
        self.gateway.changed_firewall = True
        self.gateway.trial(self.enqueue())
        self.assertEqual(self.phase(), "rejected")
        self.assertEqual(self.gateway.config.read_bytes(), OLD)

    def test_running_configuration_revision_must_match_file(self):
        snapshot = (b'{"version":1,"phase":"ready","policy":{"verified":true},'
                    b'"ingress":{"link":{"up":true}},"wan":{"link":{"up":true}},'
                    b'"vpn":{"interface":null}}')
        self.gateway.recover_after_boot()
        with patch.object(self.gateway, "apm", return_value=snapshot):
            self.assertTrue(apply.GatewayApply.healthy(self.gateway))
            apply.atomic_write(self.gateway.config, NEW)
            self.assertFalse(apply.GatewayApply.healthy(self.gateway))

    def test_selected_zapret2_profile_requires_ready_queue(self):
        self.gateway.recover_after_boot()
        for ready in (True, False):
            with self.subTest(ready=ready):
                readiness = b'true' if ready else b'false'
                snapshot = (b'{"version":1,"phase":"ready","policy":{"verified":true},'
                            b'"ingress":{"link":{"up":true}},"wan":{"link":{"up":true}},'
                            b'"vpn":{"interface":"awg-out","routeVerified":true,"handshake":1,'
                            b'"zapret2":{"queue":0,"ready":' + readiness + b'}}}')
                with patch.object(self.gateway, "apm", return_value=snapshot):
                    self.assertEqual(bool(apply.GatewayApply.healthy(self.gateway)), ready)

    def test_worker_restart_and_reboot_recover(self):
        for reboot in (False, True):
            trial_id = self.enqueue()
            self.gateway.save(self.gateway.state(), phase="applying")
            apply.atomic_write(self.gateway.config, NEW)
            if reboot:
                with patch.object(apply, "boot_id", return_value="new-boot"):
                    self.gateway.recover_after_boot()
            else:
                self.gateway.trial(trial_id)
            self.assertEqual(self.phase(), "rolled_back")
            self.assertEqual(self.gateway.config.read_bytes(), OLD)


if __name__ == "__main__":
    unittest.main()
