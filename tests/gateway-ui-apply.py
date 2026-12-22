#!/usr/bin/env python3
"""Exercise confirmed changes without restarting a real gateway."""
import asyncio
import base64
import ipaddress
from http.client import HTTPConnection
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import time
import unittest
from unittest.mock import AsyncMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ui"))
import gateway_apply as apply
import serve
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import gateway_diagnostics as diagnostics
import isp


OLD = b"GATEWAY_ON=on\nGATEWAY_DEFAULT_ACTION=block\n"
NEW = b"GATEWAY_ON=on\nGATEWAY_DEFAULT_ACTION=direct\n"


class IspTests(unittest.TestCase):
    def setUp(self):
        self.route = dict(protocol="SOCKS5", host="proxy.example.org", port=1080, cidrs="203.0.113.8/30")

    def test_lists_collapse_within_one_proxy_but_reject_cross_proxy_overlap(self):
        routes = isp.parse_routes(json.dumps([dict(self.route, cidrs="203.0.113.8, 203.0.113.9 203.0.113.8")]))
        self.assertEqual(list(map(str, routes[0]["cidrs"])), ["203.0.113.8/31"])
        with self.assertRaisesRegex(isp.RouteError, r"ISP #1 и ISP #2"):
            isp.parse_routes(json.dumps([self.route, dict(self.route, cidrs="203.0.113.10")]))

    def test_invalid_proxy_does_not_expose_credentials(self):
        for changed in [dict(cidrs=""), dict(cidrs="::1"), dict(cidrs="203.0.113.10/24"),
                        dict(host="999.0.0.1"), dict(port=0), dict(protocol="UDP"), dict(user="")]:
            with self.subTest(changed=changed), self.assertRaises(isp.RouteError) as error:
                isp.parse_routes(json.dumps([{**self.route, "user": "test", "password": "hidden", **changed}]))
            self.assertNotIn("hidden", str(error.exception))

    def test_public_isp_stats_and_bounded_probe_history(self):
        route = dict(self.route, name="ISP DE", user="private", password="secret")
        stats = route["stats"] = isp.counters(route, 1)
        self.assertNotIn("secret", json.dumps(stats))
        self.assertNotIn("private", json.dumps(stats))
        self.assertNotIn(route["host"], json.dumps(stats))

        async def run():
            limit = asyncio.Semaphore(1)
            with patch.object(isp, "exit_ip", side_effect=["192.0.2.1"] * 10 + [ConnectionError()]):
                for _ in range(11):
                    await isp.check_route(route, None, None, limit)

        asyncio.run(run())
        self.assertFalse(stats["checking"])
        self.assertEqual(len(stats["checks"]), 10)
        self.assertIsNone(stats["checks"][0]["ip"])
        self.assertEqual(stats["checks"][1]["ip"], "192.0.2.1")
        self.assertEqual((stats["tx"], stats["rx"], stats["failed"], stats["connected"]), (0, 0, 0, 0))

    def test_rate_counters_during_traffic(self):
        async def run():
            reader = asyncio.StreamReader()
            writer = Mock(drain=AsyncMock())
            stats = dict(rx=0, tx=0)
            reader.feed_data(b"test")
            reader.feed_eof()
            await isp.pump(reader, writer, stats, "tx")
            return stats
        self.assertEqual(asyncio.run(run()), dict(rx=0, tx=4))

    def test_socks_auth_and_rejected_downgrade(self):
        async def handshake(response):
            reader = asyncio.StreamReader()
            reader.feed_data(response)
            reader.feed_eof()
            writer = Mock()
            await isp.negotiate(reader, writer, dict(self.route, user="u", password="p"),
                                ipaddress.IPv4Address("203.0.113.10"), 443)
            return [call.args[0] for call in writer.write.call_args_list]

        sent = asyncio.run(handshake(bytes([5, 2, 1, 0, 5, 0, 0, 3, 1, 97, 0, 80])))
        self.assertEqual(sent, [bytes([5, 1, 2]), bytes([1, 1, 117, 1, 112]),
                                bytes([5, 1, 0, 1, 203, 0, 113, 10, 1, 187])])
        for response in (bytes([5, 0]), bytes([5, 2, 1, 1])):
            with self.assertRaises(ConnectionError):
                asyncio.run(handshake(response))


class QualityTests(unittest.TestCase):
    def test_zapret_requires_both_listener_and_rules(self):
        for rules, listener in (("0", "1"), ("1", "0"), ("1", "1")):
            with patch("builtins.print") as output:
                diagnostics.snapshot("", "ready", "", "1", "0", "0", "", "", "", "direct", "block",
                                     "0", rules, listener)
            z = json.loads(output.call_args.args[0])["vpn"]["zapret2"]
            self.assertEqual(z, dict(queue=0, listener=listener == "1", rules=rules == "1",
                                     ready=rules == listener == "1"))

    def test_adaptive_mtu(self):
        for limit in (576, 1280, 1300, 1376, 1420):
            def probe(iface, index, size, timeout):
                self.assertEqual((iface, index), ("awg-out", 7))
                return 1.0 if size <= limit else "too-large"
            with patch.object(diagnostics, "echo", side_effect=probe):
                status, mtu = diagnostics.adaptive_mtu("awg-out", 7, 1420)
                self.assertEqual(status, "confirmed" if limit == 1420 else "limited")
                self.assertTrue(limit - 16 <= mtu <= limit)

    def test_adaptive_mtu_does_not_infer_a_limit_from_missing_icmp(self):
        for responses in ([None], ["timeout"] * 4, ["timeout", "timeout", 1.0, None]):
            with patch.object(diagnostics, "echo", side_effect=responses):
                self.assertEqual(diagnostics.adaptive_mtu("vpn", 2, 1376), ("unverified", 1376))
        with patch.object(diagnostics, "echo", side_effect=["timeout", 1.0]):
            self.assertEqual(diagnostics.adaptive_mtu("vpn", 2, 1376), ("confirmed", 1376))

    def test_mtu_increase_requires_two_replies(self):
        for replies, expected in (([1.0, 3.0], 0), ([1.0, "timeout"], 1), ([None], 1), (["too-large"], 1)):
            with patch.object(diagnostics, "echo", side_effect=replies) as probe:
                self.assertEqual(diagnostics.main(["mtu-confirm", "awg-out", "7", "1420"]), expected)
                self.assertEqual(probe.call_count, len(replies))
                probe.assert_called_with("awg-out", 7, 1420, timeout=0.5)

    def test_rates_handle_resets_and_replaced_interfaces(self):
        before = dict(index=2, up=True, rx=200, tx=100)
        after = dict(index=2, up=True, rx=800, tx=0)
        self.assertEqual(diagnostics.rates(before, after, 3), {"rxBps": 200})
        self.assertEqual(diagnostics.rates(before, dict(after, index=3), 3), {})
        self.assertEqual(diagnostics.rates(before, after, 0), {})

    def test_ping_fallback_uses_vpn_df_and_rtt(self):
        output = b"rtt min/avg/max/mdev = 61.194/61.194/61.194/0.000 ms"
        with patch.object(diagnostics.socket, "socket", side_effect=PermissionError()), \
                patch.object(diagnostics.socket, "if_nametoindex", return_value=2), \
                patch.object(diagnostics.subprocess, "run", return_value=Mock(returncode=0, stdout=output)) as run:
            self.assertEqual(diagnostics.echo("awg-out", 2, 1376), 61.19)
            self.assertEqual(run.call_args.args[0], ["ping", "-4", "-n", "-q", "-I", "awg-out",
                                                    "-c", "1", "-W", "2", "-M", "do", "-s", "1348", "1.1.1.1"])
            self.assertEqual(run.call_args.kwargs["env"]["LC_ALL"], "C")

    def test_ping_fallback_rejects_replaced_interface(self):
        with patch.object(diagnostics.socket, "if_nametoindex", side_effect=[3, 2, 3]), \
                patch.object(diagnostics.subprocess, "run") as run:
            self.assertIsNone(diagnostics.system_echo("awg-out", 2, 84))
            run.assert_not_called()
            self.assertIsNone(diagnostics.system_echo("awg-out", 2, 84))
            run.assert_called_once()

    def test_ping_fallback_errors(self):
        with patch.object(diagnostics.socket, "if_nametoindex", return_value=2), \
                patch.object(diagnostics.subprocess, "run") as run:
            run.return_value = Mock(returncode=1, stdout=b"1 packets transmitted, 0 received, 100% packet loss", stderr=b"")
            self.assertEqual(diagnostics.system_echo("awg-out", 2, 84), "timeout")
            run.return_value = Mock(returncode=1, stdout=b"", stderr=b"ping: local error: message too long")
            self.assertEqual(diagnostics.system_echo("awg-out", 2, 1376), "too-large")
            run.return_value = Mock(returncode=2, stdout=b"", stderr=b"Operation not permitted")
            self.assertIsNone(diagnostics.system_echo("awg-out", 2, 84))
            run.side_effect = diagnostics.subprocess.TimeoutExpired("ping", 3)
            self.assertIsNone(diagnostics.system_echo("awg-out", 2, 84))

    def test_ping_permission_failure_is_not_loss(self):
        with patch.object(diagnostics.socket, "socket", side_effect=PermissionError()), \
                patch.object(diagnostics.socket, "if_nametoindex", return_value=1), \
                patch.object(diagnostics.subprocess, "run", side_effect=FileNotFoundError()):
            reply = diagnostics.echo("awg-out", 1, 84)
        q = diagnostics.summarize([dict(echo=reply, df=reply)], 1280)
        self.assertEqual((q["lost"], q["sent"], q["mtuStatus"]), (0, 0, "unknown"))

    def test_small_echo_and_full_size_are_independent(self):
        points = [{"echo": 42, "df": "timeout"}, {"echo": "timeout", "df": "timeout"},
                  {"echo": None, "df": None}]
        q = diagnostics.summarize(points, 1280)
        self.assertEqual((q["lost"], q["sent"], q["rttMs"], q["mtuStatus"]), (1, 2, 42, "unknown"))
        self.assertEqual(diagnostics.summarize(points + [points[0]], 1280)["mtuStatus"], "no-reply")
        self.assertEqual(diagnostics.summarize([{"echo": None, "df": "too-large"}], 1420)["mtuStatus"], "too-large")

    def test_snapshot_uses_only_public_fields_and_supports_old_history(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "history.json"
            record = dict(interface="awg-out", start=1, end=2, session="old", checks={})
            diagnostics.write_history(path, record)
            record["quality"] = dict(mtu=1280, samples=[dict(at=1, echo=5, df=7, key="secret")])
            diagnostics.write_history(path, record)
            history = diagnostics.snapshot_history(path, "awg-out", "now")
            self.assertNotIn("secret", json.dumps(history))
            self.assertEqual(history[0]["quality"]["mtuStatus"], "confirmed")
            self.assertFalse(history[0]["currentSession"])
            self.assertIsNone(history[1]["quality"])

    def test_record_transitions_once_and_hide_config(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "config"
            apply.atomic_write(path, OLD)
            monitor = serve.Monitor(["apm"], apply.GatewayApply(path), False)
            state = dict(phase="ready", observedAt=1, policy=dict(verified=True),
                         vpn=dict(interface="awg-out", routeVerified=True))
            monitor.observe(state)
            apply.atomic_write(path, NEW)
            state["observedAt"] = 2
            state["vpn"]["routeVerified"] = False
            monitor.observe(state)
            monitor.observe(state)
            events = state["monitor"]["events"]
            self.assertEqual(len(events), 2)
            self.assertTrue(any(event["warning"] for event in events))
            self.assertNotIn(apply.config_hash(NEW), json.dumps(state))

    def test_automatic_isp_checks_without_vpn(self):
        monitor = serve.Monitor(["apm"], None, True)
        stop = threading.Event()
        stop.wait = lambda seconds: stop.set()
        for verified in (False, True):
            stop.clear()
            state = dict(phase="ready", policy=dict(verified=verified), isp=[{}], vpn=dict(routeVerified=False))
            with patch.object(monitor, "snapshot", return_value=state), patch.object(monitor, "measure_isp") as check:
                monitor.schedule(stop)
                self.assertEqual(check.call_count, int(verified))
                if verified:
                    check.assert_called_once_with("all")

    def test_auto_measure_only_with_verified_route(self):
        monitor = serve.Monitor(["apm"], None, True)
        stop = threading.Event()
        stop.wait = lambda seconds: stop.set()
        for ready in (False, True):
            stop.clear()
            state = dict(phase="ready", vpn=dict(routeVerified=ready))
            with patch.object(monitor, "snapshot", return_value=state), patch.object(monitor, "measure") as measure:
                monitor.schedule(stop)
                self.assertEqual(measure.call_count, int(ready))


class RouteChanges(unittest.TestCase):
    def test_partial_coverage_and_priorities(self):
        old = diagnostics.rules({"destinations": [{"prefix": {"addr": "192.0.2.0", "len": 24}}]},
                                "direct", "block")
        new = diagnostics.rules({"destinations": ["192.0.2.0/24", "192.0.2.7"],
                                 "blocked": ["192.0.2.1"], "force_tunnel": ["192.0.2.0/31"],
                                 "isp_1": ["192.0.2.0/30"]}, "direct", "block")
        self.assertEqual(diagnostics.route_changes(old, new), [
            dict(destination="192.0.2.0", before=("DIRECT", "DIRECT"), after=("VPN", "VPN"), blocked=False),
            dict(destination="192.0.2.1", before=("DIRECT", "DIRECT"), after=("BLOCK", "BLOCK"), blocked=True),
            dict(destination="192.0.2.2/31", before=("DIRECT", "DIRECT"), after=("ISP #1", "BLOCK"), blocked=True),
        ])

    def test_defaults_include_ipv4_edges_and_preserve_link_local_and_exceptions(self):
        old = diagnostics.rules({"destinations": [{"range": ["192.0.2.1", "192.0.2.2"]}]}, "tunnel", "block")
        new = diagnostics.rules({"destinations": ["192.0.2.1", "192.0.2.2"]}, "tunnel", "direct")
        rows = diagnostics.route_changes(old, new)
        self.assertEqual([row["destination"] for row in rows], [
            "0.0.0.0–169.253.255.255", "169.255.0.0–192.0.2.0", "192.0.2.3–255.255.255.255"])
        self.assertFalse(any(row["blocked"] for row in rows))

    def test_changing_isp_does_not_count_existing_udp_block(self):
        def policy(number):
            return diagnostics.rules({"destinations": [], "isp_" + number: ["203.0.113.1"]}, "block", "direct")
        self.assertEqual(diagnostics.route_changes(policy("1"), policy("2")), [
            dict(destination="203.0.113.1", before=("ISP #1", "BLOCK"), after=("ISP #2", "BLOCK"), blocked=False)])



class DevicePanel(unittest.TestCase):
    def test_keep_local_tunnel_settings(self):
        draft = b'GATEWAY_INGRESS_IF="in0"\nWG_INTERFACE="out0"\n'
        old = draft + b'WG_MTU=auto\nBLOCK_IPV6=on\nVPN_CONNECT_TIMEOUT=7\nPERSISTENTKEEPALIVE=30\nVPN_LINK=secret\n'
        extra = serve.ingress_defaults(old, draft)
        self.assertEqual(extra, b'\nWG_MTU=auto\nBLOCK_IPV6=on\nVPN_CONNECT_TIMEOUT=7\nPERSISTENTKEEPALIVE=30\n')
        self.assertNotIn(b'WG_MTU', serve.ingress_defaults(old, draft + b'WG_MTU=adaptive\n'))
        self.assertEqual(serve.ingress_defaults(old, draft.replace(b'out0', b'other')), b'\nBLOCK_IPV6=on\n')

    def test_preview_keeps_only_missing_settings_for_same_ingress(self):
        old = (b"GATEWAY_INGRESS_IF=awg-in\nGATEWAY_INGRESS_CONFIG=/etc/apm/awg-in.conf\n"
               b"GATEWAY_INGRESS_HOST=vpn.example.org\nVPN_LINK=secret\n")
        draft = b'GATEWAY_INGRESS_IF="awg-in"\nGATEWAY_INGRESS_HOST=other.example.org\n'
        self.assertEqual(serve.ingress_defaults(old, draft), b"\nGATEWAY_INGRESS_CONFIG=/etc/apm/awg-in.conf\n")
        self.assertFalse(serve.ingress_defaults(old, b"GATEWAY_INGRESS_IF=other"))

    def start_panel(self, authenticated=True):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        (root / "dist/assets").mkdir(parents=True)
        (root / "dist/index.html").touch()
        apply.atomic_write(root / "config", OLD)
        token = b"x" * 32
        apply.atomic_write(root / "token", token)
        args = ["--config", str(root / "config"), "--port", "0"]
        if authenticated:
            args.extend(["--apply-token-file", str(root / "token")])
        with patch.object(serve, "UI_ROOT", root):
            server = serve.build_server(args)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.port = server.server_port
        self.headers = {"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{self.port}",
                        "Authorization": "Basic " + base64.b64encode(b"apm:" + token).decode()}
        return apply.GatewayApply(root / "config")

    def request(self, method, headers, payload=None, path="/api/devices"):
        client = HTTPConnection("127.0.0.1", self.port, timeout=5)
        self.addCleanup(client.close)
        client.request(method, path, json.dumps(payload) if payload else None, headers)
        return client.getresponse()

    def test_route_preview_is_bound_to_trial_and_session(self):
        self.start_panel()
        candidate = {"config": NEW.decode()}
        with patch.object(serve, "validate_preview", side_effect=lambda data: {"valid": True}), \
                patch.object(serve, "route_preview") as compare, \
                patch.object(apply.GatewayApply, "enqueue", return_value={"phase": "queued"}) as enqueue:
            compare.return_value = {"rows": [], "policyId": "first"}
            result = json.load(self.request("POST", self.headers, candidate, "/api/config/validate"))
            self.assertEqual(result["routes"], compare.return_value)
            candidate["ticket"] = result["ticket"]
            compare.return_value = {"rows": [], "policyId": "second"}
            self.assertEqual(self.request("POST", self.headers, candidate, "/api/config/apply").status, 409)
            enqueue.assert_not_called()
            compare.return_value = result["routes"]
            self.assertEqual(self.request("POST", self.headers, candidate, "/api/config/apply").status, 202)
            enqueue.assert_called_once()
            compare.side_effect = apply.ApplyError("Нет активных правил")
            result = json.load(self.request("POST", self.headers, candidate, "/api/config/validate"))
            self.assertTrue(result["valid"])
            self.assertIn("previewError", result)
            self.assertNotIn("ticket", result)

    def test_route_inspector_accepts_only_ipv4_and_keeps_panel_auth(self):
        self.start_panel()
        path = "/api/gateway/explain"
        payload = {"address": "203.0.113.5"}
        with patch.object(serve.subprocess, "run") as run:
            self.assertEqual(self.request("POST", {"Origin": self.headers["Origin"]}, payload, path).status, 401)
            for address in ("example.org", "203.0.113.0/24", "2001:db8::1", "--json", 42):
                self.assertEqual(self.request("POST", self.headers, {"address": address}, path).status, 400)
            run.assert_not_called()
            run.return_value.stdout = b'{"tcp":"ISP #1","udp":"BLOCK"}'
            response = self.request("POST", self.headers, payload, path)
            self.assertEqual(json.load(response)["udp"], "BLOCK")
            self.assertEqual(run.call_args.args[0][-4:], ["gateway", "explain", payload["address"], "--json"])
            run.side_effect = serve.subprocess.CalledProcessError(2, "apm")
            self.assertEqual(self.request("POST", self.headers, payload, path).status, 409)

    def test_probe_requires_auth_and_rejects_parallel_changes(self):
        gateway = self.start_panel()
        path = "/api/diagnostics"
        with patch.object(serve.subprocess, "run") as run:
            self.assertEqual(self.request("POST", {"Origin": self.headers["Origin"]}, {}, path).status, 401)
            gateway.save({}, phase="awaiting")
            self.assertEqual(self.request("POST", self.headers, {"seconds": 900}, path).status, 409)
            run.assert_not_called()
            gateway.save({}, phase="kept")
            run.return_value.returncode = 1
            response = self.request("POST", self.headers, {"seconds": 900}, path)
            self.assertEqual(response.status, 200)
            self.assertEqual(run.call_args.args[0][-3:], ["diagnose", "--watch", "12"])

    def test_isp_check_only_accepts_a_route_number_and_requires_authorization(self):
        gateway = self.start_panel()
        path = "/api/diagnostics"
        with patch.object(serve.subprocess, "run") as run:
            self.assertEqual(self.request("POST", {"Origin": self.headers["Origin"]}, {"isp": 1}, path).status, 401)
            for value in (True, 0, 33, "all", "https://example.com"):
                self.assertEqual(self.request("POST", self.headers, {"isp": value}, path).status, 400)
            gateway.save({}, phase="awaiting")
            self.assertEqual(self.request("POST", self.headers, {"isp": 2}, path).status, 409)
            run.assert_not_called()
            gateway.save({}, phase="kept")
            run.return_value.returncode = 1
            self.assertEqual(self.request("POST", self.headers, {"isp": 2}, path).status, 200)
            self.assertEqual(run.call_args.args[0][-3:], ["gateway", "probe-isp", "2"])

    def test_no_device_access_without_panel_password(self):
        self.start_panel(False)
        self.assertEqual(json.load(self.request("GET", {})), {"enabled": False})
        self.assertEqual(self.request("POST", self.headers, {"action": "create"}).status, 404)
        self.assertEqual(self.request("POST", self.headers, {"run": True}, "/api/diagnostics").status, 404)

    def test_authorization_and_trial_lock(self):
        gateway = self.start_panel()
        payload = {"action": "pause", "target": "phone", "revision": "old"}
        with patch.object(serve.subprocess, "run") as run:
            self.assertEqual(self.request("GET", {}).status, 401)
            self.assertEqual(self.request("POST", dict(self.headers, Origin="http://example.org"), payload).status, 403)
            gateway.save({}, phase="awaiting")
            self.assertEqual(self.request("POST", self.headers, payload).status, 409)
            run.assert_not_called()
            gateway.save({}, phase="kept")
            run.return_value = Mock(returncode=0, stdout=b'{"message":"ok"}')
            response = self.request("POST", self.headers, payload)
            self.assertEqual(response.status, 200)
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            self.assertEqual(json.loads(run.call_args.kwargs["input"]), payload)
            self.assertEqual(run.call_args.args[0][-2:], ["devices", "--request"])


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
