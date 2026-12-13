"""Synthetic, in-process coverage of the production local-only policy."""
import secrets
from base64 import b64decode, b64encode
from contextlib import ExitStack, redirect_stdout
import io
from threading import Event
from unittest.mock import Mock, patch

import production
from test_vault import FAKE_KEY, Fixture, record
from v5_api import LocalService, Service
from v5_dev import DemoReader, fake
from v5_state import alerts, now, upgrade
from vault import HttpError, provision
from vault_data import VaultError, item_from_record


class LocalMode(Fixture):
    def setUp(self):
        super().setUp()
        guards = ExitStack()
        self.addCleanup(guards.close)
        for name in ("socket.socket", "socket.getaddrinfo", "socket.getfqdn", "subprocess.Popen",
                     "production.diodos_http_port", "v5_sources.approved", "v5_api.valid_path", "v5_api.sync",
                     "v5_switch.Switch.status", "v5_switch.Switch.operate"):
            trap = guards.enter_context(patch(name, side_effect=AssertionError(name)))
            self.addCleanup(trap.assert_not_called)

        self.ident = self.insert(item_from_record(record()), "new-api")["id"]
        self.item = "/v2/items/" + self.ident
        self.v1 = "/v1/items/" + self.ident
        self.source = "e" * 32

        def seed(state):
            self.device, token = provision(state, "模拟设备")
            self.auth = "Bearer " + token
            upgrade(state)
            state["settings"].update(daily_check=True, daily_hour=0)
            state["cc_backup"] = {"at": now()}
            state["sources"][self.source] = dict(id=self.source, label="hidden-source",
                item_id=None, state="error", detail="hidden-detail", changed_at=None,
                content="hidden-content", host="hidden-host")
            alerts(state, now())

        self.change(seed)
        self.notified = Event()
        self.api = LocalService(self.store, self.notified.set)

    def overview(self):
        return self.api.call("GET", "/v2/overview", self.auth, {})

    def post(self, path, body):
        return self.api.call("POST", path, self.auth, body)

    def test_bind_uses_numeric_address_without_reverse_dns(self):
        for server_type, address in ((production.LoggedServer, "127.0.0.1"),
                                     (production.TailServer, "192.0.2.27")):
            server = server_type.__new__(server_type)
            server.server_address = (address, 0)
            server.index = 1
            server.socket = Mock()
            server.socket.getsockname.return_value = (address, 8876)
            server.server_bind()
            server.socket.bind.assert_called_once_with((address, 0))
            self.assertEqual((server.server_name, server.server_port), (address, 8876))

    def test_serve_wires_both_listeners_and_one_scheduler(self):
        with patch("production.tail_address", return_value=("fixture", 1)), \
                patch("production.AccessLog"), patch("production.LoggedServer") as local, \
                patch("production.TailServer") as tail, patch("v5_api.Service.start") as start, \
                patch.dict("os.environ", {}, clear=True), redirect_stdout(io.StringIO()):
            production.serve(self.store, 0)
        start.assert_called_once_with()
        api = local.call_args.args[1]
        self.assertIs(api, tail.call_args.args[3])
        self.assertIsInstance(api, production.OnlineService)
        self.assertIsNone(api.upstream)
        self.assertIsInstance(api.send, production.HTTPS)
        self.assertIsInstance(api.reader, production.ExportReader)
        self.assertIsInstance(api.switch, production.Detached)
        self.assertEqual(api.version, "7")

    def test_legacy_state_hidden_not_erased(self):
        before = self.get()
        data = self.overview()
        self.assertTrue(data["server"]["local_only"])
        self.assertFalse(data["settings"]["daily_check"])
        self.assertEqual((data["sources"], data["hosts"], data["alerts"]), ([], [], []))
        self.assertFalse(data["ccswitch"]["available"])
        self.assertFalse(data["ccswitch"]["can_rollback"])
        for value in ("hidden-", FAKE_KEY, self.auth, self.source):
            self.assertNotIn(value, repr(data))
        out = self.post("/v2/settings", {"stale_days": 21})
        self.assertFalse(out["settings"]["daily_check"])
        self.assertEqual(self.overview()["settings"]["stale_days"], 21)
        for key in ("sources", "alerts", "devices", "cc_backup"):
            self.assertEqual(self.get()[key], before[key])

    def test_denied_after_auth_without_writes_or_jobs(self):
        src = "/v2/sources/" + self.source
        cases = [(self.item + "/check", {"what": ["models", "quota", "probe"]}),
                 (self.item + "/test", {"model": "demo", "prompt": "hello"}),
                 (self.item + "/activate", {"app": "claude"}), ("/v2/ccswitch/rollback", {}),
                 ("/v2/check-all", {}), ("/v2/settings", {"daily_check": True}),
                 (src + "/sync", {}),
                 (src + "/reveal", {})]
        with patch.object(self.store, "save") as save, patch("v5_api.threading.Thread") as thread:
            for path, body in cases:
                with self.subTest(path=path):
                    with self.assertRaises(HttpError) as err:
                        self.api.call("POST", path, "", body)
                    self.assertEqual(err.exception.status, 401)
                    with self.assertRaises(HttpError) as err:
                        self.post(path, body)
                    self.assertEqual((err.exception.status, err.exception.code), (409, "local_only"))
            self.api.start()
            for scheduled in (True, False):
                self.assertTrue(self.api.batch.acquire(False))
                self.api.batch_run(scheduled)
            with self.assertRaises(HttpError) as err:
                self.api.remote(None, "items", self.ident, "check", {}, 0)
            self.assertEqual(err.exception.code, "local_only")
            thread.assert_not_called()
            save.assert_not_called()

    def test_location_round_trip_and_removal(self):
        before = self.get()
        body = dict(label="主机备注", host="我的 VPS 一", path="fixture-only 目录",
                    item_id=self.ident)
        source = self.post("/v2/sources", body)["source"]
        for k, v in body.items():
            self.assertEqual(source[k], v)
        self.assertEqual((source["state"], source["synced_at"], source["size"]), ("never", None, 0))
        self.assertNotIn("content", source)
        stored = self.get()
        self.assertEqual(stored["sources"], before["sources"])
        self.assertEqual(stored["alerts"], before["alerts"])
        self.assertIsInstance(stored["local_locations"], str)
        for value in (*body.values(), source["id"]):
            self.assertNotIn(value, stored["local_locations"])
        self.assertNotIn("fixture-only", repr(stored))
        self.assertNotIn(b"fixture-only", (self.store.path / "vault.bin").read_bytes())
        self.api = LocalService(self.store, self.notified.set)
        data = self.overview()
        self.assertEqual(data["sources"], [source])
        self.assertEqual(data["hosts"], [])
        self.assertNotIn("hidden-", repr(data))
        self.post(self.item + "/delete", {"confirm": self.ident})
        self.assertIsNone(self.overview()["sources"][0]["item_id"])
        path = "/v2/sources/" + source["id"] + "/delete"
        self.assertEqual(self.post(path, {"confirm": source["id"]}), {"deleted": True})
        self.assertEqual(self.overview()["sources"], [])
        self.assertEqual(self.get()["sources"], before["sources"])

    def test_location_auth_validation_and_isolation(self):
        body = dict(label="备用", host="北区 2", path="fixture-only://notes/../说明")
        ident = self.post("/v2/sources", body)["source"]["id"]
        url = "/v2/sources/" + ident
        before = self.get()
        for path, payload in (("/v2/sources", body), (url + "/delete", {"confirm": ident})):
            with self.assertRaises(HttpError) as error:
                self.api.call("POST", path, "", payload)
            self.assertEqual(error.exception.status, 401)
        cases = [("/v2/sources", body, 409), (url + "/delete", {"confirm": self.source}, 400),
                 ("/v2/sources/" + self.source + "/delete", {"confirm": self.source}, 404),
                 (url + "/sync", {}, 409), (url + "/reveal", {}, 409)]
        for extra in (dict(host=" "), dict(host="x" * 65), dict(path="x" * 513), dict(path=None),
                      dict(path="\n"), dict(label=FAKE_KEY), dict(host=FAKE_KEY), dict(path=self.auth),
                      dict(content="invalid"), dict(sync=True)):
            cases.append(("/v2/sources", dict(body, **extra), 400))
        cases.append(("/v2/sources", dict(body, item_id="d" * 32), 404))
        for path, payload, status in cases:
            with self.subTest(path=path, status=status), self.assertRaises(HttpError) as error:
                self.post(path, payload)
            self.assertEqual(error.exception.status, status)
        self.assertEqual(before, self.get())

    def test_location_cannot_enter_simulator_sync_queue(self):
        source = self.post("/v2/sources", dict(label="备用", host="demo-west", path="/exports/demo.txt"))
        ident = source["source"]["id"]
        simulator = Service(self.store, None, fake, None, DemoReader(), self.notified.set)
        with patch.object(simulator, "remote") as remote:
            for scheduled in (True, False):
                self.assertTrue(simulator.batch.acquire(False))
                simulator.batch_run(scheduled)
            jobs = [call.args[2] for call in remote.call_args_list if call.args[1] == "sources"]
            self.assertEqual(jobs, [self.source, self.source])
            self.assertNotIn(ident, jobs)
        self.assertEqual(self.overview()["sources"], [source["source"]])

    def test_location_refuses_plaintext_codec(self):
        original = self.store.codec

        def broken(action, namespace, data):
            if action == "seal":
                return data
            return original(action, namespace, data)

        before = self.get()
        with patch.object(self.store, "codec", broken), self.assertRaises(VaultError):
            self.post("/v2/sources", dict(label="note", host="test", path="fixture-only"))
        self.assertEqual(self.get(), before)

    def test_location_ciphertext_fails_closed(self):
        body = dict(label="备用", host="区域甲", path="fixture-only")
        self.post("/v2/sources", body)

        def corrupt(state):
            box = bytearray(b64decode(state["local_locations"]))
            box[-1] ^= 1
            state["local_locations"] = b64encode(box).decode("ascii")

        self.change(corrupt)
        before = self.get()
        with self.assertRaises(VaultError):
            self.overview()
        with self.assertRaises(VaultError):
            self.post("/v2/sources", dict(body, host="区域乙"))
        self.assertEqual(self.get(), before)

    def test_v1_approved_refresh_cache_and_revocation(self):
        row, = self.api.call("GET", "/v1/items", self.auth)["items"]
        self.assertTrue(self.get()["items"][self.ident]["egress"])
        for _ in range(8):
            self.assertEqual(self.post(self.v1 + "/refresh", None), {"item": row})
        self.assertFalse(self.api.refreshes.history)
        self.assertEqual(self.post(self.v1 + "/reveal", None)["api_key"], FAKE_KEY)
        self.assertTrue(self.get()["items"][self.ident]["last_used_at"])
        self.change(lambda s: s["devices"].pop(self.device))
        for call in (self.overview, lambda: self.post(self.v1 + "/refresh", None),
                     lambda: self.post(self.v1 + "/reveal", None)):
            with self.assertRaises(HttpError) as err:
                call()
            self.assertEqual(err.exception.status, 401)

    def test_management_and_local_notifications(self):
        sample = secrets.token_hex(16)
        doc = self.post("/v2/items", record(base_url="", api_key=sample))
        ident = doc["item"]["id"]
        path = "/v2/items/" + ident
        self.assertTrue(self.notified.wait(2))
        alert, = self.overview()["alerts"]
        self.assertEqual(alert["kind"], "missing_url")
        self.post("/v2/alerts/" + alert["id"] + "/dismiss", {})
        self.assertEqual(self.overview()["alerts"], [])
        updated = self.post(path + "/update", {"note": "fixture"})["item"]
        self.assertEqual(updated["note"], "fixture")
        self.assertNotIn(sample.encode(), (self.store.path / "vault.bin").read_bytes())
        self.assertTrue(self.post(path + "/delete", {"confirm": ident})["deleted"])
        self.assertEqual(len(self.overview()["items"]), 1)

    def test_injected_simulator_still_works(self):
        self.api = Service(self.store, None, fake, None, DemoReader(), self.notified.set)
        result = self.post(self.item + "/test", {"model": "demo", "prompt": "hello"})
        self.assertTrue(result["ok"])
