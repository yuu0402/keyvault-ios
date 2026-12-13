"""No real providers, actual Keychain, credentials, or installed configuration."""
import argparse
from contextlib import nullcontext, redirect_stdout, redirect_stderr
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from vault import API, LIST_BYTES, REFRESH_BYTES, Server, admin, encoded, provision, staged_import
from vault_data import PublicFields, Store, VaultError, import_file, item_from_record
from vault_upstream import PinnedHTTPS, RefreshGuard, Transport, Upstream, checked_addresses

FAKE_KEY = secrets.token_hex(16)
FAKE_RELAY = "https://relay.example"
OTHER_KEY = secrets.token_hex(16)


class FakeCodec:
    """Test-only authenticated format, NOT a production cipher or Keychain."""
    def __init__(self):
        self.secret = secrets.token_bytes(32)
        self.ready = set()

    def __call__(self, action, namespace, body):
        if action == "init":
            self.ready.add(namespace)
        if namespace not in self.ready:
            raise VaultError("fixture key missing")
        if action == "open":
            tag, data = body[:32], body[32:]
            if not hmac.compare_digest(tag, hmac.digest(self.secret, namespace + data, "sha256")):
                raise VaultError("fixture authentication failed")
        else:
            data = body
        content = bytes(ch ^ self.secret[i % 32] for i, ch in enumerate(data))
        if action == "open":
            return content
        return hmac.digest(self.secret, namespace + content, "sha256") + content


class TTY:
    def __init__(self, answer):
        self.output, self.input = io.StringIO(), io.StringIO(answer)
        self.write = self.output.write
        self.flush = self.output.flush
        self.readline = self.input.readline


def record(**overrides):
    return dict({"provider": "openai", "label": "测试账号", "api_key": FAKE_KEY,
                 "base_url": FAKE_RELAY}, **overrides)


class Fixture(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name)
        self.store = Store(self.path / "vault", FakeCodec())
        self.store.init()

    def get(self):
        with self.store.locked() as fd:
            return self.store.load(fd)[1]

    def change(self, fn):
        with self.store.locked() as fd:
            vault_id, state = self.store.load(fd)
            fn(state)
            self.store.save(fd, vault_id, state)

    def insert(self, row, adapter=None):
        if adapter:
            row["egress"] = {"adapter": adapter, "origin": row["base_url"].removesuffix("/v1"),
                             "generation": "test"}
        self.change(lambda s: s["items"].update({row["id"]: row}))
        return row


class StorageAndImport(Fixture):
    def test_preview_and_cli_scan_entire_vault_and_incoming_batch(self):
        other = self.insert(item_from_record(record(api_key=OTHER_KEY)))
        pending_only = secrets.token_hex(16)
        with self.assertRaises(VaultError):
            item_from_record(record(provider=OTHER_KEY))
        for rows in ([item_from_record(record(label="prefix " + OTHER_KEY.upper()))],
                     [item_from_record(record(label="prefix " + pending_only)),
                      item_from_record(record(api_key=pending_only))]):
            tty = TTY("IMPORT\n")
            with self.assertRaises(VaultError):
                staged_import(self.store, rows, tty)
            self.assertEqual(tty.output.getvalue(), "")
        self.assertEqual(len(self.get()["items"]), 1)
        a = item_from_record(record())
        # This is the vulnerable legacy shape, not an accepted import payload.
        a.update(provider=other["key"], label=other["key"], source=other["key"],
                 base_url="https://" + other["key"] + ".example/v1",
                 models=["safe", other["key"].upper()])
        self.insert(a, "new-api")
        self.change(lambda s: provision(s, OTHER_KEY))
        output = io.StringIO()
        with redirect_stdout(output):
            admin(argparse.Namespace(command="items"), self.store)
            admin(argparse.Namespace(command="devices"), self.store)
        self.assertNotIn(OTHER_KEY, output.getvalue().casefold())
        listed = json.loads(output.getvalue().splitlines()[0])
        self.assertEqual(next(item for item in listed if item["id"] == a["id"])["provider"], "other")

    def test_provision_and_revoke_from_local_admin(self):
        terminal = TTY("")
        stdout, stderr = io.StringIO(), io.StringIO()
        row = self.insert(item_from_record(record()))
        with patch("vault.open_tty") as tty, redirect_stdout(stdout), redirect_stderr(stderr):
            tty.return_value.__enter__.return_value = terminal
            admin(argparse.Namespace(command="add-device", label="fixture"), self.store)
            device, = self.get()["devices"].keys()
            self.assertIn("dv1_" + device + ".", terminal.output.getvalue())
            admin(argparse.Namespace(command="revoke-device", id=device), self.store)
            bad = dict(command="approve-egress", id=row["id"], adapter="new-api", origin="https://other.example")
            with self.assertRaises(VaultError):
                admin(argparse.Namespace(**bad), self.store)
            bad["origin"] = FAKE_RELAY
            admin(argparse.Namespace(**bad), self.store)
            self.assertEqual(self.get()["items"][row["id"]]["egress"]["origin"], FAKE_RELAY)
            admin(argparse.Namespace(command="disable-egress", id=row["id"]), self.store)
        self.assertFalse(self.get()["devices"])
        self.assertIsNone(self.get()["items"][row["id"]]["egress"])
        self.assertNotIn("dv1_", stdout.getvalue() + stderr.getvalue())

    def test_state_permissions_and_corruption_fail_closed(self):
        blob = self.store.path / "vault.bin"
        self.insert(item_from_record(record()))
        self.assertEqual(os.stat(self.store.path).st_mode & 0o777, 0o700)
        self.assertEqual(os.stat(blob).st_mode & 0o777, 0o600)
        self.assertEqual(os.stat(self.store.path / "lock").st_mode & 0o777, 0o600)
        content = blob.read_bytes()
        self.assertNotIn(FAKE_KEY.encode(), content)
        with self.assertRaises(VaultError):
            self.store.init()
        self.assertEqual(blob.read_bytes(), content)
        os.chmod(blob, 0o644)
        with self.assertRaises(VaultError):
            self.get()
        os.chmod(blob, 0o600)
        blob.write_bytes(content[:-1] + bytes([content[-1] ^ 1]))
        with self.assertRaises(VaultError):
            self.get()
        blob.write_bytes(content)
        self.store.codec.ready.clear()
        with self.assertRaises(VaultError):
            self.get()
        self.assertEqual(blob.read_bytes(), content)

    def test_atomic_replace_failure_leaves_previous_bytes(self):
        blob = self.store.path / "vault.bin"
        before = blob.read_bytes()
        with patch("vault_data.os.replace", side_effect=OSError):
            with self.assertRaises(OSError):
                self.insert(item_from_record(record()))
        self.assertEqual(blob.read_bytes(), before)
        self.assertEqual({f.name for f in self.store.path.iterdir()}, {"lock", "vault.bin"})

    def test_no_symlink_state_or_import(self):
        blob = self.store.path / "vault.bin"
        elsewhere = self.path / "elsewhere"
        blob.rename(elsewhere)
        blob.symlink_to(elsewhere)
        with self.assertRaises(OSError):
            self.get()
        with self.assertRaises(OSError):
            import_file(blob, "export")

    def test_preview_cancel_confirm_dedup_and_read_only_source(self):
        path = self.path / "export.json"
        path.write_text(json.dumps({"items": [record(), record(provider="GPT",
                        base_url="HTTPS://RELAY.EXAMPLE:443/v1/"),
                        {"label": "仅标签", "provider": "codex", "kind": "account"}]}))
        before = path.read_bytes()
        selected = import_file(path, "export")
        tty = TTY("no\n")
        self.assertEqual(staged_import(self.store, selected, tty), 0)
        self.assertNotIn(FAKE_KEY, tty.output.getvalue())
        self.assertIn(FAKE_KEY[:4] + "…" + FAKE_KEY[-4:], tty.output.getvalue())
        self.assertFalse(self.get()["items"])
        self.assertEqual(staged_import(self.store, selected, TTY("IMPORT\n")), 2)
        self.assertEqual(staged_import(self.store, selected, TTY("IMPORT\n")), 0)
        self.assertEqual(path.read_bytes(), before)

    def test_narrow_cc_switch_and_no_oauth_or_config_in_state(self):
        path = self.path / "provider.json"
        claude = {"name": "synthetic", "settingsConfig": {"env": {
            "ANTHROPIC_BASE_URL": "https://api.anthropic.com",
            "ANTHROPIC_API_KEY": FAKE_KEY, "ANTHROPIC_AUTH_TOKEN": secrets.token_hex(16)}}}
        path.write_text(json.dumps(claude))
        row, = import_file(path, "claude")
        self.assertEqual(row["source"], "cc-switch:claude")
        self.assertNotIn("session-", repr(row))
        del claude["settingsConfig"]["env"]["ANTHROPIC_API_KEY"]
        path.write_text(json.dumps(claude))
        with self.assertRaises(VaultError):
            import_file(path, "claude")
        codex = {"name": "synthetic", "settingsConfig": {
            "auth": {"OPENAI_API_KEY": FAKE_KEY, "tokens": {"refresh_token": (excluded_value := secrets.token_hex(16))}},
            "config": '[model_providers.example]\nbase_url = "https://relay.example/v1" # safe\n'}}
        path.write_text(json.dumps(codex))
        row, = import_file(path, "codex")
        self.assertEqual(row["base_url"], FAKE_RELAY + "/v1")
        self.assertNotIn(excluded_value, repr(row))
        codex["settingsConfig"]["config"] += 'base_url = "https://other.example"'
        path.write_text(json.dumps(codex))
        with self.assertRaises(VaultError):
            import_file(path, "codex")
        for bad in [record(refresh_token=secrets.token_hex(8)), record(api_key="eyJ" + secrets.token_hex(16)),
                    record(api_key="-".join(("sk", "ant", "oat01", "")) + secrets.token_hex(16)), record(label=FAKE_KEY)]:
            with self.assertRaises(VaultError):
                item_from_record(bad)

    def test_invalid_urls_and_duplicate_json_keys(self):
        for url in ("http://relay.example", "https://relay.example:444", "https://example:@relay.example",
                    "https://relay.example?key=x", "https://relay.example/#", "https://relay.example/a",
                    "https://relay.example/%2e", "https://127.0.0.1", "https://169.254.169.254",
                    "https://127.0.0.0x01", "https://[::1]", "https://relay.local"):
            with self.subTest(url=url), self.assertRaises(VaultError):
                item_from_record(record(base_url=url))
        path = self.path / "duplicate.json"
        path.write_text('{"items":[],"items":[]}')
        with self.assertRaises(ValueError):
            import_file(path, "export")


class HTTP(Fixture):
    def setUp(self):
        super().setUp()
        result = []
        self.change(lambda s: result.extend(provision(s, "fixture")))
        self.device, self.token = result
        self.calls = []
        self.handler = lambda *args: {"data": [{"id": "Demo-Model"}]}

        def fake_transport(*args):
            self.calls.append(args)
            return self.handler(*args)

        self.server = Server(0, API(self.store, Upstream(fake_transport)))
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)

    def request(self, method="GET", path="/v1/items", auth=True, headers=None, body=None):
        headers = dict(headers or {})
        if auth:
            headers["Authorization"] = "Bearer " + (self.token if auth is True else auth)
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=4)
        try:
            conn.request(method, path, headers=headers, body=body)
            with conn.getresponse() as reply:
                data = reply.read()
                self.assertEqual(reply.getheader("Cache-Control"), "no-store")
                self.assertIsNone(reply.getheader("Access-Control-Allow-Origin"))
                return reply.status, json.loads(data) if data else None
        finally:
            conn.close()

    def test_loopback_auth_revocation_and_request_boundary(self):
        self.assertEqual(self.server.server_address[0], "127.0.0.1")
        self.assertEqual(self.request(auth=False)[0], 401)
        wrong = self.token[:-2] + ("AA" if not self.token.endswith("AA") else "BB")
        self.assertEqual(self.request(auth=wrong)[0], 401)
        self.assertEqual(self.request(headers={"Host": "wrong.example"})[0], 403)
        self.assertEqual(self.request(headers={"Origin": "https://fake.example"})[0], 403)
        self.assertEqual(self.request("OPTIONS", auth=False)[0], 401)
        self.assertEqual(self.request("OPTIONS")[0], 405)
        self.assertEqual(self.request("GET", body=b"fixture")[0], 400)
        self.assertEqual(self.request("GET", path="//v1/items")[0], 400)
        self.assertEqual(self.request(), (200, {"items": [], "next_cursor": None}))
        self.assertNotIn(self.token, self.get()["devices"][self.device]["sha256"])
        self.change(lambda s: s["devices"].pop(self.device))
        self.assertEqual(self.request()[0], 401)

    def test_account_and_reveal_rate(self):
        row = self.insert(item_from_record(record()))
        path = "/v1/items/" + row["id"] + "/reveal"
        self.assertNotIn(FAKE_KEY, repr(self.request()[1]))
        self.assertEqual(self.request("GET", path)[0], 404)
        self.assertEqual(self.request("POST", path + "?x=y")[0], 404)
        for _ in range(3):
            self.assertEqual(self.request("POST", path),
                             (200, {"api_key": FAKE_KEY, "base_url": FAKE_RELAY + "/v1"}))
        self.assertEqual(self.request("POST", path)[0], 429)
        account = self.insert(item_from_record({"label": "账号", "provider": "codex", "kind": "account"}))
        self.assertEqual(self.request("POST", "/v1/items/" + account["id"] + "/reveal")[0], 409)
        self.assertEqual(self.calls, [])

    def test_refresh_contract_default_off_then_approved_and_filter(self):
        row = self.insert(item_from_record(record()))
        path = "/v1/items/" + row["id"] + "/refresh"
        self.assertEqual(self.request("POST", path)[1]["item"]["quota"]["state"], "unknown")
        self.assertEqual(self.calls, [])
        self.change(lambda s: s["items"][row["id"]].update(egress={
            "adapter": "new-api", "origin": FAKE_RELAY, "generation": "test"}))
        self.handler = lambda root, adapter, operation, *rest: (
            {"data": [{"id": "Demo-Model"}, {"id": FAKE_KEY}, {"id": "demo-model"}]}
            if operation == "models" else {"code": True, "data": {
                "unlimited_quota": False, "total_available": 0}})
        status, response = self.request("POST", path)
        self.assertEqual(status, 200)
        self.assertEqual(response["item"]["models"], ["Demo-Model"])
        self.assertEqual(response["item"]["quota"]["display"], "令牌剩余额度 0")
        self.assertEqual(response["item"]["quota"]["state"], "available")
        self.assertEqual(response["item"]["quota"]["last_success"]["display"], "令牌剩余额度 0")
        self.assertEqual({a[:3] for a in self.calls},
                         {(FAKE_RELAY, "new-api", "models"), (FAKE_RELAY, "new-api", "usage")})
        self.assertEqual(self.request(path="/v1/items?model=DEMO-MODEL")[1],
                         {"items": [response["item"]], "next_cursor": None})
        self.assertEqual(self.request(path="/v1/items?model=no-match")[1],
                         {"items": [], "next_cursor": None})
        self.assertEqual(self.request(path="/v1/items?model=a&model=b")[0], 400)
        self.assertEqual(self.request(path="/v1/items?model=")[0], 400)

    def test_revoke_during_refresh_blocks_write_back(self):
        row = self.insert(item_from_record(record(base_url="https://api.openai.com")), "openai")

        def revoke(*_):
            self.change(lambda s: s["devices"].pop(self.device))
            return {"data": [{"id": "Never-Committed"}]}

        self.handler = revoke
        self.assertEqual(self.request("POST", "/v1/items/" + row["id"] + "/refresh")[0], 401)
        self.assertEqual(self.get()["items"][row["id"]]["models"], [])

    def test_corrupt_envelope_returns_no_store_and_generic_error(self):
        (self.store.path / "vault.bin").write_bytes(b"invalid fixture")
        self.assertEqual(self.request(path="/v1/items?unexpected=fixture"),
                         (503, {"error": "vault_unavailable"}))

    def test_public_paths_do_not_echo_other_keys_or_device_bearers(self):
        self.insert(item_from_record(record(api_key=OTHER_KEY)))
        numeric = str(secrets.randbelow(900000000000) + 100000000000)
        self.insert(item_from_record(record(api_key=numeric)))
        blocked = item_from_record(record(base_url="https://" + OTHER_KEY.upper() + ".example"))
        self.insert(blocked)
        self.assertEqual(self.request("POST", "/v1/items/" + blocked["id"] + "/reveal")[0], 409)
        row = item_from_record(record(base_url=FAKE_RELAY + "/v1"))
        row.update(models=[OTHER_KEY, "legacy-safe"], label=self.token)
        self.insert(row, "new-api")
        for path in ("/v1/items", "/v1/items?model=" + OTHER_KEY):
            status, data = self.request(path=path)
            self.assertEqual(status, 200)
            self.assertNotIn(OTHER_KEY, repr(data).casefold())
            self.assertNotIn(self.token, repr(data))
        self.handler = lambda root, adapter, operation, *rest: (
            {"data": [{"id": "prefix-" + OTHER_KEY.upper()}, {"id": self.token}, {"id": "Public"}]}
            if operation == "models" else {"code": True, "data": {
                "unlimited_quota": False, "total_available": int(numeric)}})
        path = "/v1/items/" + row["id"] + "/refresh"
        status, data = self.request("POST", path)
        self.assertEqual(status, 200)
        self.assertEqual(data["item"]["models"], ["Public"])
        self.assertEqual(data["item"]["models_status"]["state"], "partial")
        self.assertEqual(data["item"]["quota"]["state"], "unknown")
        for secret in (OTHER_KEY, self.token, numeric):
            self.assertNotIn(secret.casefold(), repr(data).casefold())
        self.assertNotIn(OTHER_KEY, repr(self.get()["items"][row["id"]]["models"]).casefold())

    def test_refresh_stops_between_calls_on_revocation_disable_and_reapproval(self):
        for adapter, base, operation in (("new-api", FAKE_RELAY, "models"),
                                          ("anthropic", "https://api.anthropic.com", "models")):
            for change, expected in (("revoke", 401), ("disable", 409), ("reapprove", 409)):
                with self.subTest(adapter=adapter, change=change):
                    credentials = []
                    self.change(lambda s: credentials.extend(provision(s, "fixture-second")))
                    self.device, self.token = credentials
                    row = self.insert(item_from_record(record(provider=adapter, base_url=base)), adapter)
                    path = "/v1/items/" + row["id"] + "/refresh"
                    after_first = []
                    self.calls.clear()
                    self.server.api.refreshes.history.clear()

                    def first(*_):
                        def mutate(s):
                            target = s["items"][row["id"]]
                            if change == "revoke":
                                s["devices"].pop(self.device)
                            elif change == "disable":
                                target["egress"] = None
                            else:
                                target["egress"]["generation"] = "new-generation"
                        self.change(mutate)
                        after_first.append((self.store.path / "vault.bin").read_bytes())
                        return {"data": [{"id": "Must-Not-Commit"}],
                                "has_more": True, "last_id": "Must-Not-Commit"}

                    self.handler = first
                    self.assertEqual(self.request("POST", path)[0], expected)
                    self.assertEqual([call[2] for call in self.calls], [operation])
                    self.assertEqual((self.store.path / "vault.bin").read_bytes(), after_first[0])

    def test_deadline_cancels_lingering_first_call_without_second_or_write(self):
        for adapter, root in (("new-api", FAKE_RELAY), ("anthropic", "https://api.anthropic.com")):
            with self.subTest(adapter=adapter):
                row = self.insert(item_from_record(record(provider=adapter, base_url=root)), adapter)
                before = (self.store.path / "vault.bin").read_bytes()
                self.server.api.upstream.timeout = 0.2
                self.calls.clear()
                started, release = threading.Event(), threading.Event()
                def first(*_):
                    started.set()
                    release.wait(3)
                    return {"data": [{"id": "Too-Late"}], "has_more": True, "last_id": "Too-Late"}
                self.handler = first
                try:
                    self.assertEqual(self.request("POST", "/v1/items/" + row["id"] + "/refresh")[0], 504)
                    self.assertTrue(started.is_set())
                finally:
                    release.set()
                    self.assertTrue(self.server.api.upstream.slot.acquire(timeout=3))
                    self.server.api.upstream.slot.release()
                self.assertEqual([call[2] for call in self.calls], ["models"])
                self.assertEqual((self.store.path / "vault.bin").read_bytes(), before)

    def test_production_transport_rechecks_after_connect_before_sending_credentials(self):
        row = self.insert(item_from_record(record()), "new-api")
        sends, connected = [], []
        revoke = lambda: self.change(lambda s: s["devices"].pop(self.device))

        class Connection:
            def __init__(self, *args):
                self.sock = type("FakeSocket", (), {"settimeout": lambda *args: None})()
            def connect(self):
                connected.append(True)
                revoke()
            def request(self, *args, **kwargs):
                sends.append(args)
            def close(self):
                pass

        transport = Transport(lambda *_: [answer("8.8.8.8")], Connection)
        self.server.api.upstream.transport = transport
        self.assertEqual(self.request("POST", "/v1/items/" + row["id"] + "/refresh")[0], 401)
        self.assertEqual(connected, [True])
        self.assertEqual(sends, [])

    def test_refresh_unknown_retains_last_success_but_empty_is_authoritative(self):
        row = self.insert(item_from_record(record(base_url=FAKE_RELAY)), "new-api")
        path = "/v1/items/" + row["id"] + "/refresh"
        success = lambda root, adapter, operation, *rest: (
            {"data": [{"id": "Previous"}]} if operation == "models" else
            {"code": True, "data": {"unlimited_quota": False, "total_available": 2}})
        self.assertEqual(self.request()[1]["items"][0]["models_status"]["state"], "unchecked")
        self.handler = success
        history = self.request("POST", path)[1]["item"]
        self.handler = lambda *_: None
        when_unknown = self.request("POST", path)[1]["item"]
        self.assertEqual(when_unknown["models"], ["Previous"])
        self.assertEqual(when_unknown["models_status"]["state"], "unknown")
        self.assertEqual(when_unknown["models_status"]["last_success_at"],
                         history["models_status"]["last_success_at"])
        self.assertEqual(when_unknown["quota"]["state"], "unknown")
        self.assertEqual(when_unknown["quota"]["last_success"], history["quota"]["last_success"])
        self.handler = lambda *_: {"data": []}
        empty = self.request("POST", path)[1]["item"]
        self.assertEqual(empty["models"], [])
        self.assertEqual(empty["models_status"]["state"], "empty")

    def test_page_limit_order_model_filter_invalid_cursor_and_maximum_bytes(self):
        rows = []
        models = [f"m{i:04d}" + "Z" * 123 for i in range(512)]
        for i in reversed(range(1, 16)):
            row = item_from_record(record(label="测" * 100))
            row.update(id=f"{i:032x}", models=models if i != 15 else [], kind="api_key")
            rows.append(row)
        self.change(lambda s: s["items"].update({item["id"]: item for item in rows}))
        status, page = self.request(path="/v1/items?model=" + models[-1].lower())
        self.assertEqual(status, 200)
        self.assertEqual([int(x["id"], 16) for x in page["items"]], list(range(1, 13)))
        self.assertEqual(len(page["items"][0]["models"]), 512)
        self.assertGreater(len(encoded(page)), 800_000)
        self.assertLessEqual(len(encoded(page)), LIST_BYTES)
        cursor = page["next_cursor"]
        status, second = self.request(path="/v1/items?cursor=" + cursor + "&model=" + models[-1])
        self.assertEqual(status, 200)
        self.assertEqual([int(x["id"], 16) for x in second["items"]], [13, 14])
        self.assertIsNone(second["next_cursor"])
        for bad in ("bogus", "0" * 32, cursor.upper(),
                    cursor + "&cursor=" + cursor):
            self.assertEqual(self.request(path="/v1/items?cursor=" + bad)[0], 400)
        status, item = self.request("POST", "/v1/items/" + page["items"][0]["id"] + "/refresh")
        self.assertEqual(status, 200)
        self.assertEqual(len(item["item"]["models"]), 512)
        self.assertLessEqual(len(encoded(item)), REFRESH_BYTES)

    def test_loopback_proxy_fixture_rewrites_host_and_preserves_authorization(self):
        server = self.server

        class Proxy(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_GET(self):
                host = "127.0.0.1:" + str(server.server_port) if self.path != "/wrong-host" else "proxy.invalid"
                headers = {"Host": host}
                token = self.headers.get("Authorization")
                if token and self.path != "/drop-auth":
                    headers["Authorization"] = token
                conn = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=3)
                try:
                    conn.request("GET", "/v1/items", headers=headers)
                    with conn.getresponse() as result:
                        payload = result.read()
                        self.send_response_only(result.status)
                        self.send_header("Cache-Control", result.getheader("Cache-Control"))
                        self.send_header("Content-Length", str(len(payload)))
                        self.end_headers()
                        self.wfile.write(payload)
                finally:
                    conn.close()

        with HTTPServer(("127.0.0.1", 0), Proxy) as proxy:
            thread = threading.Thread(target=proxy.serve_forever, kwargs={"poll_interval": 0.01})
            thread.start()
            try:
                for route, code in (("/", 200), ("/drop-auth", 401), ("/wrong-host", 403)):
                    conn = http.client.HTTPConnection("127.0.0.1", proxy.server_port, timeout=3)
                    try:
                        conn.request("GET", route, headers={"Authorization": "Bearer " + self.token})
                        with conn.getresponse() as result:
                            self.assertEqual(result.status, code)
                            self.assertEqual(result.getheader("Cache-Control"), "no-store")
                            self.assertNotIn(self.token.encode(), result.read())
                    finally:
                        conn.close()
            finally:
                proxy.shutdown()
                thread.join()


def answer(address):
    addr = (address, 443, 0, 0) if ":" in address else (address, 443)
    return (socket.AF_INET6 if ":" in address else socket.AF_INET,
            socket.SOCK_STREAM, socket.IPPROTO_TCP, "", addr)


class UpstreamSecurity(unittest.TestCase):
    def test_dns_all_answers_forbidden_ranges_and_single_resolution(self):
        valid = checked_addresses("relay.example", lambda *_: [answer("8.8.8.8"), answer("2606:4700::1")])
        self.assertEqual(len(valid), 2)
        for address in ("127.0.0.1", "127.0.0.2", "169.254.169.254", "169.254.1.1", "192.0.0.9",
                        "192.88.99.1", "198.18.0.1", "224.1.1.1", "240.0.0.1", "203.0.113.1",
                        "::1", "::ffff:8.8.8.8", "64:ff9b::808:808", "fc00::1", "fe80::1",
                        "2002::1", "2001:db8::1", "3fff::1"):
            with self.subTest(address=address), self.assertRaises(ValueError):
                checked_addresses("relay.example", lambda *_: [answer("8.8.8.8"), answer(address)])

    def test_pinned_socket_keeps_original_tls_server_name(self):
        deadline = time.monotonic() + 8
        conn = PinnedHTTPS("relay.example", [(socket.AF_INET, ("8.8.8.8", 443))], deadline)
        self.assertTrue(conn._context.check_hostname)
        self.assertEqual(conn._context.verify_mode, ssl.CERT_REQUIRED)
        with patch("vault_upstream.socket.socket") as factory, patch.object(conn._context, "wrap_socket") as wrap:
            raw = factory.return_value.__enter__.return_value
            raw.getpeername.return_value = ("8.8.8.8", 443)
            conn.connect()
            raw.connect.assert_called_once_with(("8.8.8.8", 443))
            wrap.assert_called_once_with(raw, server_hostname="relay.example")

    def test_transport_fixed_paths_no_redirect_no_host_mismatch(self):
        requests, resolves = [], []

        class Response:
            status = 302
            def __enter__(self):
                return self
            def __exit__(self, *_):
                pass
            def read(self, *_):
                raise AssertionError("redirect response body should not be read")

        class Connection:
            def __init__(self, host, pinned, deadline):
                requests.append((host, pinned))
            def request(self, method, path, headers):
                requests.append((method, path, headers))
            def connect(self):
                self.sock = type("FakeSocket", (), {"settimeout": lambda *args: None})()
            def getresponse(self):
                return Response()
            def close(self):
                pass

        def resolve(host, *args):
            resolves.append(host)
            return [answer("8.8.8.8")]

        transport = Transport(resolve, Connection)
        guard = RefreshGuard(lambda _: nullcontext(), 8)
        self.assertIsNone(transport("https://api.openai.com", "openai", "models", FAKE_KEY, guard))
        self.assertEqual(resolves, ["api.openai.com."])
        self.assertEqual(requests[0], ("api.openai.com", [(socket.AF_INET, ("8.8.8.8", 443))]))
        self.assertEqual(requests[1][1], "/v1/models")
        self.assertEqual(requests[1][2]["Authorization"], "Bearer " + FAKE_KEY)
        for args in [(FAKE_RELAY, "openai", "models"), ("https://api.openai.com", "openai", "unknown"),
                     ("https://api.openai.com", "new-api", "usage")]:
            with self.assertRaises((ValueError, KeyError)):
                transport(*args, FAKE_KEY, guard)
        self.assertEqual(len(requests), 2)

    def test_official_models_and_malformed_quota(self):
        def get(provider, url, transport, adapter=None):
            row = item_from_record(record(provider=provider, base_url=url))
            row["egress"] = {"origin": url, "adapter": adapter or provider}
            return Upstream(transport).refresh(row, RefreshGuard(lambda _: nullcontext(), 8),
                                                PublicFields([row]).safe)

        calls = []
        def anth(root, adapter, op, key, deadline, cursor):
            calls.append((root, op, cursor))
            return ({"data": [{"id": "Claude-B"}]} if cursor else
                    {"data": [{"id": "Claude-A"}], "has_more": True, "last_id": "Claude-A"})
        models, state = get("anthropic", "https://api.anthropic.com", anth)
        self.assertEqual(models, ("available", ["Claude-A", "Claude-B"]))
        self.assertEqual(state["state"], "unsupported")
        self.assertEqual(calls, [("https://api.anthropic.com", "models", None),
                                 ("https://api.anthropic.com", "models", "Claude-A")])
        _, unknown = get("new-api", FAKE_RELAY, lambda *a: {"code": True, "data": {
            "unlimited_quota": False, "total_available": True}})
        self.assertEqual(unknown["state"], "unknown")
