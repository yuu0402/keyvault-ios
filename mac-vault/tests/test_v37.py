"""Every key is read again, free of charge, soon enough; a refused one turns dead without any model being asked."""
import tempfile
import time
import unittest
from pathlib import Path

from v5_api import ASK_SECONDS, VERIFY_SECONDS, OnlineService
from v5_state import edit, upgrade
from vault import provision
from vault_data import Store


class Site:
    """A relay that answers its free endpoints and records every request."""
    def __init__(self):
        self.status, self.sent = 200, []

    def __call__(self, row, path, payload, guard):
        self.sent.append(("POST" if payload is not None else "GET", path.split("?")[0]))
        if self.status != 200:
            return self.status, {"error": {"code": "invalid_api_key", "message": "invalid token"}}
        if path.endswith("/models"):
            return 200, {"object": "list", "data": [{"id": "gpt-5.4"}]}
        return 200, {"hard_limit_usd": 20, "total_usage": 100}


class Revalidation(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.store = Store(Path(folder.name) / "vault", lambda action, vid, data: data)
        self.store.path.mkdir(mode=0o700)
        self.store.init()
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            _, token = provision(state, "测试设备")
            upgrade(state)
            row = edit(state, dict(label="relay", provider="other", base_url="https://relay.example/v1",
                                   api_key="made-" + str(time.time_ns())))
            self.ident = row["id"]
            self.store.save(fd, vid, state)
        self.auth = "Bearer " + token
        self.site = Site()
        self.api = OnlineService(self.store, None, self.site, type("D", (), {"status": lambda self, s: dict(
            available=False, detail="", can_rollback=False, last_backup_at=None, last_switch=None,
            claude=dict(current_name="", item_id=None), codex=dict(current_name="", item_id=None))})(), None)

    def row(self):
        with self.store.locked() as fd:
            return self.store.load(fd)[1]["items"][self.ident]

    def age(self, seconds):
        """As if the last pass had been this long ago."""
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            row = state["items"][self.ident]
            row["watch_at"] = row["verify_at"] = time.time() - seconds
            self.store.save(fd, vid, state)

    def test_free_reads_only_and_a_time_of_verification(self):
        self.api.refresh_due()
        row = self.row()
        self.assertTrue(row["alive"]["ok"])
        self.assertIn(("GET", "/v1/models"), self.site.sent)
        self.assertEqual({method for method, _ in self.site.sent}, {"GET"})
        self.assertFalse((row.get("usable") or {}).get("ok"), "a list never turns into a working verdict")

    def test_a_key_that_died_turns_dead_within_the_interval(self):
        self.api.refresh_due()
        self.site.status = 401
        self.age(VERIFY_SECONDS - 60)
        self.api.refresh_due()
        self.assertTrue(self.row()["alive"]["ok"], "not due yet")
        self.age(VERIFY_SECONDS + 1)
        self.api.refresh_due()
        row = self.row()
        self.assertEqual((row["health"]["state"], row["alive"]["ok"], row["alive"]["cause"]), ("error", False, "key_invalid"))
        self.assertNotIn("usable", row, "a free read writes no conversation record")
        self.assertLessEqual(VERIFY_SECONDS, 3600)
        # And comes back when the site takes it again.
        self.site.status = 200
        self.age(VERIFY_SECONDS + 1)
        self.api.refresh_due()
        self.assertEqual((self.row()["health"]["state"], self.row()["alive"]["ok"]), ("ok", True))
        self.assertEqual({method for method, _ in self.site.sent}, {"GET"})

    def test_an_outage_settles_nothing(self):
        self.api.refresh_due()
        before = self.row()["alive"]
        self.site.status = 503
        self.age(VERIFY_SECONDS + 1)
        self.api.refresh_due()
        self.assertEqual(self.row()["alive"], before)
        self.assertNotEqual(self.row()["health"]["state"], "error")

    def test_the_app_can_bring_a_pass_forward_but_not_hammer(self):
        self.api.refresh_due()
        seen = len(self.site.sent)
        self.assertEqual(self.api.call("POST", "/v2/verify", self.auth, {}), {"queued": True})
        self.age(10)
        self.api.refresh_due()
        self.assertEqual(len(self.site.sent), seen, "asked again seconds later")
        self.age(ASK_SECONDS + 1)
        self.api.asked = time.time()
        self.api.refresh_due()
        self.assertGreater(len(self.site.sent), seen)


if __name__ == "__main__":
    unittest.main()
