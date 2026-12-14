"""Only synthetic identities, disposable trees, injected transports and loopback."""
import secrets
from contextlib import closing, nullcontext
from hashlib import sha256
from http.client import HTTPConnection
import io
import json
from pathlib import Path
import sqlite3
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch, MagicMock
from urllib.parse import quote

import production
from test_vault import FakeCodec, record, FAKE_KEY
from v5_checks import Call, query, check, TOKEN, BILL, USAGE, SUB, PATHS, HTTPS
from v5_dev import build, fake
from v5_sources import approved, protocol, u32, string, valid_path
from v5_state import alerts, edit, now
import v5_switch
from vault import provision
from vault_data import item_from_record, Store
from vault_upstream import RefreshGuard


class ServerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.api, self.token, self.folder = build(Path(temp.name))
        self.server = production.LoggedServer(0, self.api, production.AccessLog(self.folder / "logs"))
        self.worker = threading.Thread(target=self.server.serve_forever, args=(.01,), daemon=True)
        self.worker.start()
        self.addCleanup(self.shutdown)
        self.overview = self.get()
        self.item = self.overview["items"][0]
        self.url = "/v2/items/" + self.item["id"]

    def shutdown(self):
        self.api.stop.set()
        self.server.shutdown()
        self.worker.join(3)
        self.server.server_close()
        self.assertTrue(self.api.batch.acquire(timeout=3))

    def req(self, path, body=None, code=200, **headers):
        conn = HTTPConnection(*self.server.server_address, timeout=4)
        method = "GET" if body is None else "POST"
        values = {"Authorization": "Bearer " + self.token, "Content-Type": "application/json"}
        values.update(headers)
        if isinstance(body, dict):
            body = json.dumps(body).encode()
        try:
            conn.request(method, path, body, values)
            resp = conn.getresponse()
            raw = resp.read()
            self.assertEqual(resp.status, code, (path, resp.status))
            self.assertEqual(resp.getheader("Cache-Control"), "no-store")
            data = json.loads(raw)
            if code == 429:
                self.assertGreater(int(resp.getheader("Retry-After")), 0)
            if code != 200 and path.startswith("/v2/"):
                self.assertEqual(set(data), {"error", "message"})
                self.assertNotIn(FAKE_KEY, repr(data))
            return data
        finally:
            conn.close()

    def get(self):
        return self.req("/v2/overview")

    def test_overview_and_http_boundary(self):
        self.assertEqual(self.overview["server"]["version"], "5")
        self.assertEqual(len(self.overview["items"]), 8)
        self.assertEqual(len(self.overview["sources"]), 2)
        self.assertEqual({x["probe"]["verdict"] for x in self.overview["items"]},
                         {"match", "suspect", "swapped", "insufficient", "unchecked"})
        self.req("/v2/overview", code=403, Origin="null")
        self.req("/v2/overview", code=403, Host="localhost")
        self.req("/v2/overview", code=401, Authorization="Bearer " + secrets.token_hex(8))
        for raw in (b"[]", b'{"a":1,"a":1}', b"\xff", b"", b'{"x":NaN}', b"{" + b" " * 65535 + b"}"):
            self.req("/v2/settings", raw, 400)
        self.req("/v2/settings", {}, 400, **{"Content-Type": "text/plain"})
        self.req("/v2/settings", {}, 400, **{"Transfer-Encoding": "chunked"})
        self.req("/v1/items", {}, 400)
        self.req(self.url + "/update", {"label": "private_label"})
        log = next((self.folder / "logs").glob("*.log")).read_text()
        self.assertIn("/v2/items/:id/update", log)
        for secret in (self.token, self.item["id"], "private_label"):
            self.assertNotIn(secret, log)

    def test_crud_reset_dedup_and_mask(self):
        b = record(base_url="", kind="api_key", tags=["备用"], note="说明", expires_at="2028-01-01T08:00:00+08:00")
        item = self.req("/v2/items", b)["item"]
        self.assertEqual(item["expires_at"], "2028-01-01T00:00:00+00:00")
        self.assertEqual(item["health"]["state"], "missing_url")
        self.req("/v2/items", b, 409)
        path = "/v2/items/" + item["id"]
        self.req(path + "/update", {"note": FAKE_KEY}, 400)
        self.req(path + "/update", {"base_url": "http://localhost"}, 400)
        self.req(path + "/update", {"base_url": "https://updated.example", "tags": ["主力"]})
        item = self.req(path + "/check", {"what": ["models", "quota", "probe"]})["item"]
        self.assertEqual(item["probe"]["verdict"], "match")
        item = self.req(path + "/update", {"api_key": secrets.token_hex(16)})["item"]
        self.assertEqual(item["models"], [])
        self.assertEqual(item["quota"]["state"], "unchecked")
        self.assertEqual(item["probe"]["verdict"], "unchecked")
        self.req(path + "/delete", {"confirm": "wrong"}, 400)
        self.assertTrue(self.req(path + "/delete", {"confirm": item["id"]})["deleted"])
        self.req(path + "/delete", {}, 404)

    def test_probe_budget_history_and_test(self):
        self.req(self.url + "/check", {"what": ["wrong"]}, 400)
        doc = self.req(self.url + "/check", {"what": ["probe", "quota"]})["item"]
        self.assertEqual(len(doc["quota"]["history"]), 1)
        self.req(self.url + "/check", {"what": ["probe"]}, 429)
        self.req(self.url + "/test", {"prompt": "x" * 2001, "model": "gpt"}, 400)
        test = {"model": "gpt", "prompt": "hello"}
        self.assertTrue(self.req(self.url + "/test", test)["ok"])
        self.api.send = lambda *_: (401, {"error": {"code": "invalid_api_key", "message": FAKE_KEY}})
        doc = self.req(self.url + "/test", test)
        self.assertFalse(doc["ok"])
        self.assertNotIn(FAKE_KEY, str(doc))
        self.assertIn("error", [a["kind"] for a in self.get()["alerts"]])

    def test_settings_dismiss_and_rearm(self):
        self.req("/v2/settings", {"daily_hour": 24}, 400)
        self.req("/v2/settings", {"mac_notify": 1}, 400)
        self.req("/v2/alerts/other/dismiss", {}, 404)
        low = next(a for a in self.overview["alerts"] if a["kind"] == "low_quota")
        path = "/v2/alerts/" + quote(low["id"], safe="") + "/dismiss"
        self.assertNotIn(low, self.req(path, {})["alerts"])
        self.assertNotIn(low, self.get()["alerts"])
        sent = threading.Event()
        self.api.notifier = sent.set
        self.req("/v2/settings", {"low_quota_percent": 1, "mac_notify": True})
        result = self.req("/v2/settings", {"low_quota_percent": 30})
        self.assertTrue(sent.wait(1))
        self.assertIn(low["id"], [a["id"] for a in result["alerts"]])

    def test_sources_round_trip_change_and_limit(self):
        b = dict(host="demo-west", label="Test", path="/exports/fixture.txt", item_id=self.item["id"])
        self.req("/v2/sources", dict(b, host="invalid"), 400)
        self.req("/v2/sources", dict(b, path="/../invalid"), 400)
        src = self.req("/v2/sources", b)["source"]
        path = "/v2/sources/" + src["id"]
        self.assertEqual(src["state"], "ok")
        self.assertNotIn("content", src)
        self.req(path + "/sync", {"invalid": 1}, 400)
        self.assertIsNone(self.req(path + "/sync", {})["source"]["changed_at"])
        self.api.reader.files["demo-west"] = ("甲" * 6000).encode()
        changed = self.req(path + "/sync", {})["source"]
        self.assertNotEqual(src["fingerprint"], changed["fingerprint"])
        self.assertTrue(changed["changed_at"])
        self.assertIn("source_changed", [a["kind"] for a in self.get()["alerts"]])
        self.assertEqual(len(self.req(path + "/reveal", {})["content"]), 5461)
        self.api.reader.files["demo-west"] = b"x" * 65537
        self.assertEqual(self.req(path + "/sync", {})["source"]["state"], "error")
        self.assertIn("source_error", [a["kind"] for a in self.get()["alerts"]])
        self.req(path + "/delete", {}, 400)
        self.req(path + "/delete", {"confirm": src["id"]})
        self.req(path + "/reveal", {}, 404)
        self.req(path + "/sync", {}, 404)

    def test_old_encrypted_rows_existing_device_and_shared_rate(self):
        api = self.api
        store = Store(self.folder / "old", FakeCodec())
        store.init()
        api.store = store
        with store.locked() as fd:
            vid, state = store.load(fd)
            _, self.token = provision(state, "old phone")
            row = item_from_record(record())
            state["items"][row["id"]] = row
            devices = state["devices"]
            store.save(fd, vid, state)
        self.assertNotIn(FAKE_KEY, str(self.get()))
        self.assertEqual(self.req("/v1/items")["items"][0]["id"], row["id"])
        path = "/v1/items/" + row["id"] + "/reveal"
        for _ in range(20):
            self.assertEqual(self.req(path, b"")["api_key"], FAKE_KEY)
        self.req(path, b"", 429)
        src = self.req("/v2/sources", dict(host="demo-west", label="A", path="/exports/demo"))["source"]
        self.req("/v2/sources/" + src["id"] + "/reveal", {}, 429)
        self.assertTrue(self.get()["items"][0]["last_used_at"])
        with store.locked() as fd:
            self.assertEqual(store.load(fd)[1]["devices"], devices)
        self.assertNotIn(FAKE_KEY.encode(), (store.path / "vault.bin").read_bytes())

    def test_switch_rollback_both_and_backup_modes(self):
        cc = self.api.switch
        self.req("/v2/ccswitch/rollback", {}, 409)
        self.req(self.url + "/activate", {"app": "unknown"}, 400)
        for app, index, original in (("codex", 0, b'# fixture\n[mcp_servers.demo]\nurl="local"\n'),
                                     ("claude", 6, b'{ "permissions": {} }\n')):
            cc.files[app].write_bytes(original)
            cc.files["settings"].write_bytes(b'{ "test": true }\n')
            with closing(sqlite3.connect(cc.db)) as db:
                db.execute("INSERT INTO providers VALUES('before',?,'old','{}',1)", (app,))
                db.commit()
            def snap():
                with closing(sqlite3.connect(cc.db)) as db:
                    rows = db.execute("SELECT * FROM providers ORDER BY app_type,id").fetchall()
                return sha256(repr(rows).encode()+cc.files[app].read_bytes()+cc.files["settings"].read_bytes()).hexdigest()
            before = snap()
            ident = self.overview["items"][index]["id"]
            result = self.req("/v2/items/" + ident + "/activate", {"app": app, "model": "demo"})
            self.assertEqual(result["ccswitch"][app]["item_id"], ident)
            self.assertNotEqual(before, snap())
            folder = cc.backups / result["backup_id"]
            self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((folder / "snapshot.bin").stat().st_mode), 0o600)
            self.assertIn(b"permissions" if app == "claude" else b"mcp_servers", cc.files[app].read_bytes())
            self.assertFalse(self.req("/v2/ccswitch/rollback", {})["ccswitch"]["can_rollback"])
            print("CC", app, "original", before, "restored", snap())
            self.assertEqual(before, snap())

    def test_switch_auto_recovery(self):
        cc = self.api.switch
        cc.files["settings"].write_bytes(b"{}")
        real = v5_switch.put
        def broken(path, data):
            if path == cc.files["codex"]:
                raise OSError
            return real(path, data)
        with patch("v5_switch.put", broken):
            self.req(self.url + "/activate", {"app": "codex"}, 409)
        self.assertEqual(cc.files["settings"].read_bytes(), b"{}")
        self.assertFalse(self.get()["ccswitch"]["can_rollback"])

    def test_switch_existing_and_refuse_conflict(self):
        cc = self.api.switch
        with self.api.store.locked() as fd:
            row = self.api.store.load(fd)[1]["items"][self.item["id"]]
        config, _ = v5_switch.codex(row, "demo", None, False)
        with closing(sqlite3.connect(cc.db)) as db:
            db.execute("INSERT INTO providers VALUES('existing','codex','fixture',?,0)", (json.dumps(config),))
            db.commit()
        self.req(self.url + "/activate", {"app": "codex"})
        self.assertEqual(json.loads(cc.files["settings"].read_text())["currentProviderCodex"], "existing")
        original = cc.files["codex"].read_bytes()
        cc.files["codex"].write_bytes(b"# user edit")
        self.req("/v2/ccswitch/rollback", {}, 409)
        self.assertEqual(cc.files["codex"].read_bytes(), b"# user edit")
        cc.files["codex"].write_bytes(original)
        self.req("/v2/ccswitch/rollback", {})
        self.assertFalse(cc.files["codex"].exists())
        with closing(sqlite3.connect(cc.db)) as db:
            self.assertEqual(db.execute("SELECT id,is_current FROM providers").fetchall(), [("existing", 0)])

    def test_revoked_while_connecting(self):
        def revoke(row, path, payload, guard):
            with self.api.store.locked() as fd:
                vid, state = self.api.store.load(fd)
                state["devices"].clear()
                self.api.store.save(fd, vid, state)
            with guard.sending(row["base_url"]):
                self.fail("send must be fenced")
        self.api.send = revoke
        self.req(self.url + "/check", {"what": ["models"]}, 401)

    def test_daily_manual_duplicates(self):
        self.assertTrue(self.req("/v2/check-all", {})["started"])
        self.req("/v2/check-all", {}, 429)
        self.assertTrue(self.api.batch.acquire(timeout=4))
        self.api.batch.release()
        self.assertTrue(self.get()["server"]["last_daily_run"])
        with patch.object(self.api, "remote") as remote:
            self.api.batch.acquire()
            self.api.batch_run(True)
            remote.assert_not_called()
            with self.api.store.locked() as fd:
                vid, state = self.api.store.load(fd)
                state.pop("daily_date")
                state["settings"]["daily_hour"] = 0
                self.api.store.save(fd, vid, state)
            for _ in range(2):
                self.api.batch.acquire()
                self.api.batch_run(True)
            self.assertEqual(remote.call_count, 9)


class Adapters(unittest.TestCase):
    def test_no_redirect_no_error_body_and_no_unlisted_path(self):
        row = edit({"items": {}}, record())
        guard = RefreshGuard(lambda _: nullcontext(), 5)
        wire = HTTPS(lambda: 1234)
        connection = MagicMock()
        response = connection.getresponse.return_value.__enter__.return_value
        response.status = 302
        with patch("v5_checks.proxy_dns_guard"), patch("v5_checks.DiodosHTTPS", return_value=connection) as make:
            self.assertEqual(wire(row, TOKEN, None, guard), (302, {}))
            self.assertEqual(make.call_args.args[:2], ("relay.example", 1234))
            self.assertEqual(connection.request.call_count, 1)
            response.read.assert_not_called()
            with self.assertRaises(ValueError):
                wire(row, "//other.example", None, guard)

    def test_expiry_stale_and_history(self):
        state = {"items": {}}
        row = edit(state, record(expires_at="2000-01-01T00:00:00Z"))
        row["created_at"] = "2000-01-01T00:00:00+00:00"
        visible, _ = alerts(state, now())
        self.assertEqual({a["kind"] for a in visible}, {"stale", "expiring"})
        row["probe_v5"]["history"] = [{"at": now(), "verdict": "match"}] * 30
        row["quota_v5"]["history"] = [dict(at="2020-01-01T00:00:00+00:00", remaining=1, used=1)] * 60
        check(row, Call(row, fake, RefreshGuard(None, 5)), ["quota", "probe"], "gpt-4.1-mini", lambda _: True)
        self.assertEqual(len(row["probe_v5"]["history"]), 30)
        self.assertEqual(len(row["quota_v5"]["history"]), 60)

    def test_quota_chain_and_cache(self):
        cases = [
            ("relay.example", TOKEN, {"code": True, "data": dict(total_granted=90, total_available=9, total_used=81, unlimited_quota=False)}, 9),
            ("relay.example", BILL, dict(hard_limit_usd=25), 24),
            ("relay.example", SUB, dict(quota=dict(limit=50, used=7, remaining=43, unit="USD")), 43),
            ("relay.example", SUB, dict(mode="unrestricted", balance=4.3), 4.3),
            ("api.deepseek.com", PATHS["deepseek"], dict(balance_infos=[dict(currency="CNY", total_balance="5.25")]), 5.25),
            ("api.moonshot.cn", PATHS["moon"], dict(data=dict(available_balance=2.5)), 2.5),
            ("openrouter.ai", PATHS["router"], dict(data=dict(limit_remaining=1.25, usage=8.75, limit=10)), 1.25)]
        for host, path, response, left in cases:
            calls = []
            def wire(row, url, *_):
                calls.append(url)
                if url == PATHS["credits"]:
                    return 200, dict(data=dict(total_credits=50, total_usage=8.75))
                return (200, response) if url == path else (200, dict(total_usage=100)) if url == USAGE else (404, {})
            row = record(base_url="https://" + host)
            call = Call(row, wire, RefreshGuard(None, 5))
            q = query(row, call)
            self.assertEqual(q["remaining"], left)
            self.assertEqual(q["state"], "available")
            calls.clear()
            query(row, call)
            self.assertEqual(calls[0], path)
        for host in ("api.anthropic.com", "api.openai.com", "api.siliconflow.cn", "relay.example"):
            row = record(base_url="https://" + host)
            q = query(row, Call(row, lambda *_: (404, {}), RefreshGuard(None, 4)))
            self.assertTrue(q["reason"])
            self.assertEqual(q["state"], "unsupported")
        self.assertEqual(query(row, Call(row, lambda *_: (503, {}), RefreshGuard(None, 4)))["state"], "unknown")

    def test_bounded_probe(self):
        for host, expected in (("offline", "insufficient"), ("good", "match"), ("suspect", "suspect"), ("swapped", "swapped")):
            state = dict(items={})
            row = edit(state, record(base_url="https://" + host + ".example"))
            requests = []
            def send(row, path, payload, guard):
                requests.append(payload)
                return fake(row, path, payload, guard)
            check(row, Call(row, send, RefreshGuard(None, 5)), ["probe"], "gpt-4.1-mini", lambda _: True)
            self.assertEqual(row["probe_v5"]["verdict"], expected)
            self.assertEqual(len(row["probe_v5"]["evidence"]), 5)
            self.assertLessEqual(len(requests), 4)
            self.assertTrue(all(x["max_tokens"] <= 64 for x in requests))

    def test_source_allowlist_and_sftp_frames(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "config"
            p.write_text("Host safe\n HostName test.example\nHost bad\n IdentityFile ~/.ssh/master\n"
                         "Host backdoor\nHost disabled-example\nHost other\n HostName 192.0.2.45\nHost *\n")
            self.assertEqual(list(approved(p)), ["safe"])
        self.assertFalse(valid_path("/root/.ssh/id_rsa"))
        class Pipe:
            stdin = io.BytesIO()
            stdout = io.BytesIO()
        attr = u32(5) + struct.pack(">Q", 3) + u32(stat.S_IFREG | 0o600)
        for ident, (kind, data) in enumerate([(2, b""), (105, attr), (102, string(b"h")), (105, attr),
                                              (103, string(b"abc")), (105, attr), (105, attr), (101, u32(0))]):
            Pipe.stdout.write(string(bytes([kind]) + u32(ident or 3) + data))
        Pipe.stdout.seek(0)
        self.assertEqual(protocol(Pipe, "/exports/test"), b"abc")
        Pipe.stdin.seek(0)
        codes = []
        while True:
            size = Pipe.stdin.read(4)
            if not size:
                break
            codes.append(Pipe.stdin.read(int.from_bytes(size, "big"))[0])
        self.assertEqual(codes, [1, 7, 3, 8, 5, 8, 7, 4])

    def test_real_cli_curl_loopback_only(self):
        import socket
        with tempfile.TemporaryDirectory() as d, socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
            sock.close()
            cmd = [sys.executable, "-B", "production.py", "serve-dev", "--dir", d, "--port", str(port)]
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                try:
                    token = proc.stdout.readline().strip()
                    self.assertTrue(token.startswith("dv1_"))
                    url = "http://127.0.0.1:%s/v2/overview" % port
                    result = subprocess.run(["/usr/bin/curl", "-q", "--noproxy", "*", "-fsS", "--max-time", "5",
                                             "-H", "@-", url], text=True, input="Authorization: Bearer "+token+"\n",
                                            capture_output=True)
                    self.assertEqual(result.returncode, 0)
                    data = json.loads(result.stdout)
                    print(" ".join(cmd), "curl", url, "exit", result.returncode, "version", data["server"]["version"],
                          "items", len(data["items"]), "sources", len(data["sources"]))
                    self.assertEqual(len(data["items"]), 8)
                    self.assertNotIn(token, result.stdout)
                finally:
                    proc.terminate()
                    proc.wait(5)
