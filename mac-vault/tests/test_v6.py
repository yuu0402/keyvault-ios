"""V6 owner workflows against disposable vaults. No production connections."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock

from v5_api import OnlineService
from v5_checks import Call, DASH, DASH_USAGE, SELF, TOKEN, query
from v5_dev import build
from vault import HttpError
from vault_upstream import RefreshGuard


class Quota(unittest.TestCase):
    def balance(self, table, host="relay.example"):
        def wire(row, path, payload, guard):
            self.assertIsNone(payload)
            return (200, table[path]) if path in table else (404, {})
        call = Call({"base_url": "https://" + host}, wire, RefreshGuard(None, 5))
        return query(call.row, call), call.status

    def test_self(self):
        result, _ = self.balance({SELF: dict(success=True, data=dict(quota=0, used_quota=12))})
        self.assertEqual((result["remaining"], result["unit"]), (0, "站点额度"))

    def test_user_limited(self):
        result, _ = self.balance({TOKEN: dict(data=dict(unlimited_quota=True, user_quota=32))})
        self.assertFalse(result["unlimited"])
        self.assertEqual(result["remaining"], 32)

    def test_subscription(self):
        result, _ = self.balance({DASH: dict(hard_limit_usd=8), DASH_USAGE: dict(total_usage=125)})
        self.assertEqual(result["remaining"], 6.75)
        result, _ = self.balance({DASH_USAGE: dict(total_usage=30)})
        self.assertEqual(result["state"], "unsupported")
        result, _ = self.balance({DASH_USAGE: dict(remaining_usd=1.5)})
        self.assertEqual(result["remaining"], 1.5)

    def test_no_relay_routes_on_official(self):
        for host in ("api.openai.com", "api.anthropic.com"):
            result, status = self.balance({}, host)
            self.assertEqual(status, [])
            self.assertEqual(result["state"], "unsupported")


class Online(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base, token, _ = build(Path(temp.name))
        self.api = OnlineService(base.store, None, Mock(wraps=base.send), base.switch, base.reader, lambda: None)
        self.auth = "Bearer " + token
        self.overview = self.api.call("GET", "/v2/overview", self.auth, {})
        item = next(r for r in self.overview["items"] if r["kind"] == "api_key" and r["base_url"])
        self.url = "/v2/items/" + item["id"]

    def test_daily_slot(self):
        self.assertFalse(self.overview["server"]["local_only"])
        self.assertEqual(self.overview["server"]["version"], "7")
        # Online mode rejects legacy probes without spending a daily slot.
        with self.assertRaises(HttpError) as blocked:
            self.api.call("POST", self.url + "/check", self.auth, {"what": ["probe"]})
        self.assertEqual(blocked.exception.status, 409)
        self.api.send.assert_not_called()
        self.api.call("POST", self.url + "/check", self.auth, {"what": ["quota"]})
        count = self.api.send.call_count
        self.assertGreater(count, 0)
        with self.assertRaises(HttpError) as duplicate:
            self.api.call("POST", self.url+"/check", self.auth, {"what":["models","quota"]})
        self.assertEqual(duplicate.exception.status, 429)
        self.assertEqual(self.api.send.call_count, count)

    def test_bound_origin(self):
        for url in ("https://new.example",""):
            with self.assertRaises(HttpError) as caught:
                self.api.call("POST",self.url+"/update",self.auth,dict(base_url=url))
            self.assertEqual(caught.exception.status,409)
        self.api.send.assert_not_called()

    def test_batch_excludes_old_locations(self):
        self.api.remote = Mock()
        self.assertTrue(self.api.batch.acquire(False))
        self.api.batch_run(False)
        self.assertTrue(self.api.remote.called)
        self.assertTrue(all(c.args[1] == "items" for c in self.api.remote.call_args_list))
        self.assertTrue(self.api.batch.acquire(False))
        self.api.remote.reset_mock()
        self.api.batch_run(True)
        self.api.remote.assert_not_called()
