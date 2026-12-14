"""V38: what a free read may and may not conclude. Synthetic answers only; no network."""
import time
import unittest

import usable
from test_v37 import Revalidation
from v5_api import VERIFY_SECONDS


class Site:
    def __init__(self):
        self.status, self.doc, self.sent = 200, {}, []

    def __call__(self, row, path, payload, guard):
        assert payload is None, "a paid request"
        self.sent.append(path.split("?")[0])
        if not path.endswith("/models"):
            return 404, {}
        if not self.status:
            raise OSError("offline")
        return self.status, self.doc


def listed(*names):
    return {"object": "list", "data": [{"id": n} for n in names]}


BAD = {"error": {"code": "invalid_api_key"}}


class Base(Revalidation):
    test_free_reads_only_and_a_time_of_verification = None
    test_a_key_that_died_turns_dead_within_the_interval = None
    test_an_outage_settles_nothing = None
    test_the_app_can_bring_a_pass_forward_but_not_hammer = None

    def setUp(self):
        super().setUp()
        self.site = Site()
        self.api.send = self.site

    def prepare(self, base="https://relay.example/v1"):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            row = state["items"][self.ident]
            row["base_url"] = base
            row["models"] = ["gpt-5", "gpt-4o", "glm-5"]
            row["usable"] = dict(usable.record([{"name": "gpt-5", "at": usable.stamp(), "ms": 100}],
                                               [("glm-5", "rate_limited")]), sent=2)
            self.store.save(fd, vid, state)

    def read(self, status, doc):
        self.site.status, self.site.doc = status, doc
        self.age(VERIFY_SECONDS + 1)
        self.api.refresh_due()
        return self.row()


class Verdicts(Base):
    def test_only_an_outright_refusal_condemns_a_key(self):
        for name, status, doc in (("offline", 0, {}), ("503 with a code", 503, BAD), ("queued", 429, {}),
                                  ("queued with a code", 429, BAD), ("outage", 503, {}), ("bare 403", 403, {}),
                                  ("gateway page", 401, {}), ("page", 200, {}), ("empty list", 200, listed())):
            self.prepare()
            self.read(200, listed("gpt-5", "gpt-4o", "glm-5"))
            before = self.row()["alive"]
            row = self.read(status, doc)
            self.assertEqual(row["alive"], before, name + " settled something")
            self.assertNotEqual(row["health"]["state"], "error", name)
            self.assertTrue(row["last_try"]["result"] != "ok", name)
        row = self.read(401, BAD)
        self.assertEqual((row["alive"]["ok"], row["alive"]["cause"], row["health"]["state"]), (False, "key_invalid", "error"))

    def test_recovery_takes_back_only_the_refusal(self):
        self.prepare()
        for status, doc in ((200, listed("gpt-5", "gpt-4o", "glm-5")), (401, BAD), (200, listed("gpt-5", "gpt-4o", "glm-5"))):
            row = self.read(status, doc)
        self.assertTrue(row["alive"]["ok"])
        self.assertEqual([m["name"] for m in row["usable"]["models"]], ["gpt-5"])
        self.assertEqual([f["name"] for f in row["usable"]["failed"]], ["glm-5"], "the failure is not wiped")
        for status, doc in ((401, BAD), (200, listed("gpt-4o"))):
            row = self.read(status, doc)
        self.assertEqual(row["models"], ["gpt-4o"])
        self.assertEqual(row["usable"]["models"], [], "a retired model is not brought back")
        self.assertIn("gpt-5", [m["name"] for m in row["usable"]["history"]])

    def test_an_empty_list_keeps_the_last_success_time(self):
        self.prepare()
        first = self.read(200, listed("gpt-5"))["models_status"]["last_success_at"]
        time.sleep(1.1)
        row = self.read(200, listed())
        self.assertEqual((row["models_status"]["last_success_at"], row["last_try"]["result"]), (first, "no_list"))
        self.assertGreater(row["models_status"]["last_attempt_at"], first)


class Clocks(Base):
    def marks(self, **values):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            state["items"][self.ident].update(values)
            self.store.save(fd, vid, state)

    def settings(self, minutes):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            state["settings"]["refresh_minutes"] = minutes
            self.store.save(fd, vid, state)

    def test_the_balance_follows_the_setting_and_the_list_its_own_half_hour(self):
        self.settings(1440)
        self.api.refresh_due()
        self.site.sent.clear()
        now = time.time()
        self.marks(watch_at=now - 3600, verify_at=now - 1900)
        self.api.refresh_due()
        self.assertEqual(self.site.sent, ["/v1/models"], "a day between balance reads, half an hour between lists")

    def test_a_balance_wait_does_not_hold_back_the_list(self):
        now = time.time()
        self.marks(retry_at=now + 3000, verify_at=now - 400)
        self.api.asked = now
        self.api.refresh_due()
        self.assertEqual(self.site.sent, ["/v1/models"])

    def test_a_clock_set_back_does_not_stall_the_passes(self):
        now = time.time()
        self.marks(watch_at=now + 90000, verify_at=now + 90000, retry_at=now + 200000, cooldown_until=now + 200000)
        self.api.refresh_due()
        self.assertIn("/v1/models", self.site.sent)
        self.assertLess(self.row()["verify_at"], now + 60)


if __name__ == "__main__":
    unittest.main()
