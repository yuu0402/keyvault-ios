"""The independent review's counter-examples, offline. Synthetic identities and figures only."""
import secrets
import json
import unittest
from contextlib import redirect_stdout
import io

import production
import usable
from test_vault import record
from v5_checks import Call, check, query, usability, PATHS
from v5_state import blank_quota, edit, metrics, reserve_fingerprint, upgrade, FP_MODELS
from vault import HttpError
from vault_upstream import RefreshGuard


def openrouter(key, credits, status=200):
    def wire(row, path, *_):
        if path == PATHS["router"]:
            return 200, dict(data=key)
        if path == PATHS["credits"]:
            return status, credits
        return 404, {}
    row = record(base_url="https://openrouter.ai/api/v1")
    row.update(quota_v5=blank_quota(), health=dict(state="ok"))
    return row, Call(row, wire, RefreshGuard(None, 8))


def key(limit=None, left=None, used=1.0):
    return dict(limit=limit, limit_remaining=left, usage=used, creator_user_id="u")


def credit(bought, spent, **more):
    return dict(data=dict(total_credits=bought, total_usage=spent), **more)


class Balance(unittest.TestCase):
    def read(self, *args, **kw):
        row, call = openrouter(*args, **kw)
        check(row, call, ["quota"], None, lambda _: True)
        return row, row["quota_v5"]

    def test_invalid_figures_are_never_money(self):
        for bad in (credit(10, -2), credit(-1, 0), credit(10, 2, success=False), {"error": "nope"}, {}):
            row, q = self.read(key(100, 83.0), bad)
            self.assertEqual((q["state"], q["remaining"], q["display"]), ("unknown", None, "余额没查到"), bad)
            # A failed balance read is not a successful one: no history point, no success time.
            self.assertEqual((q["history"], row["quota"].get("last_success")), ([], None))
            self.assertNotIn("last_success_at", metrics(row))

    def test_debt_and_key_cap_are_told_apart(self):
        _, q = self.read(key(100, 83.0), credit(10, 12))
        self.assertEqual((q["remaining"], q["limited_by"], q["reason"]), (-2, "account", "账户欠费了。"))
        _, q = self.read(key(10, -0.5), credit(100, 1))
        self.assertEqual((q["remaining"], q["limited_by"]), (0, "key"))
        self.assertIn("上限用完了，账户里还有钱", q["reason"])
        self.assertEqual(q["details"][1]["remaining"], 0)

    def test_old_records_never_pass_the_key_cap_off_as_money(self):
        row = record(base_url="https://openrouter.ai/api/v1")
        old = dict(blank_quota("available", ""), kind="balance", unit="USD", remaining=83.74, total=100, checked_at="x")
        old["history"] = [dict(at="2026-12-13T00:00:00+00:00", remaining=83.74, used=16.26)]
        row["quota_v5"] = old
        view = metrics(row)
        self.assertEqual((view["state"], view["display"], view["remaining"], view["history"]), ("unknown", "待刷新", None, []))
        self.assertNotIn("83.74", json.dumps(view))


class Verification(unittest.TestCase):
    def official(self, status, doc, before=None):
        row = record(base_url="https://api.deepseek.com/v1")
        row.update(health=dict(state="unknown"), models=[], models_status=dict(last_success_at=None))
        if before:
            row["usable"] = before
        call = Call(row, lambda *_: (status, doc), RefreshGuard(None, 8))
        usability(row, call, lambda _: True)
        self.standing = row.get("alive")
        return row.get("usable"), row["health"]["state"]

    def test_only_a_real_model_list_verifies_a_vendor_key(self):
        listed = {"data": [{"id": "deepseek-chat"}]}
        good, _ = self.official(200, listed)
        self.assertEqual((good["ok"], good["models"], good["listed"]), (True, [], True))
        for body in ({}, {"data": []}, {"object": "list"}):
            self.assertIsNone(self.official(200, body)[0], body)
        refused, health = self.official(200, {"error": {"code": "invalid_api_key", "message": "bad key"}})
        self.assertEqual((refused["ok"], refused["cause"], health), (False, "key_invalid", "error"))

    def test_a_refused_list_read_is_kept_apart_from_what_answered(self):
        before = dict(ok=True, cause=None, models=[dict(name="deepseek-chat", at="2026-12-01T00:00:00+00:00")], history=[])
        # V39: where the request came from is not about the key; nothing is recorded against it.
        for status, body in ((403, {"error": {"code": "unsupported_country_region_territory"}}),
                             (429, {"error": {"message": "not available in your region"}})):
            now, _ = self.official(status, body, dict(before))
            self.assertTrue(now["ok"])  # what a real request showed stays as it was
            self.assertIsNone(self.standing)
        queued, _ = self.official(429, {"error": "slow down"}, dict(before))
        self.assertTrue(queued["ok"])
        self.assertIsNone(self.standing)  # being queued on a list read settles nothing
        kept, _ = self.official(503, {}, dict(before))
        self.assertTrue(kept["ok"])  # an outage is not a refusal

    def test_every_balance_refresh_verifies_a_vendor_key_for_free(self):
        for host, provider, balance in (("api.deepseek.com/v1", "deepseek", PATHS["deepseek"]),
                                        ("dashscope.aliyuncs.com/compatible-mode/v1", "qwen", None)):
            seen = []

            def wire(row, path, payload, guard, host=host, balance=balance):
                seen.append((path, payload))
                if path.endswith("/models"):
                    return 200, {"data": [{"id": "model-a"}]}
                if path == balance:
                    return 200, {"balance_infos": [{"currency": "CNY", "total_balance": "5"}]}
                return 404, {}
            row = edit({"items": {}}, dict(base_url="https://" + host, label="demo", provider=provider,
                                           api_key=secrets.token_hex(16)))
            check(row, Call(row, wire, RefreshGuard(None, 8)), ["quota"], None, lambda _: True)
            self.assertEqual((row["usable"]["ok"], row["usable"]["listed"]), (True, True), host)
            self.assertEqual([p for _, p in seen if p is not None], [], "nothing paid")

    def test_the_aggregator_is_verified_by_its_key_call_even_when_the_list_is_too_big(self):
        def wire(row, path, *_):
            if path == PATHS["router"]:
                return 200, dict(data=key(100, 5))
            if path == PATHS["credits"]:
                return 200, credit(10, 1)
            return 200, {}  # an oversized list reads as an empty body
        row = edit({"items": {}}, dict(base_url="https://openrouter.ai/api/v1", label="demo", provider="openrouter",
                                       api_key=secrets.token_hex(16)))
        check(row, Call(row, wire, RefreshGuard(None, 8)), ["quota"], None, lambda _: True)
        self.assertTrue(row["alive"]["ok"])
        self.assertIsNone(row["models_status"]["last_success_at"])
        self.assertEqual(row["last_try"]["misses"], 0)

    def test_a_refresh_keeps_what_a_real_chat_showed(self):
        before = dict(ok=True, cause=None, models=[dict(name="deepseek-chat", at="t")], history=[])
        now, _ = self.official(200, {"data": [{"id": "deepseek-chat"}]}, dict(before))
        self.assertEqual(([m["name"] for m in now["models"]], now["listed"]), (["deepseek-chat"], True))

    def test_region_words_beat_the_busy_fallback(self):
        self.assertEqual(usable.classify(429, "This model is not available in your region"), "region")
        self.assertEqual(usable.classify(429, "too many requests"), "rate_limited")


class Oversize(unittest.TestCase):
    def test_a_size_refusal_never_changes_what_works(self):
        row = dict(base_url="https://relay.example/v1", models=["gpt-a", "glm-b"],
                   usable=dict(ok=True, models=[dict(name="gpt-a", at="t"), dict(name="glm-b", at="t")], history=[]))
        kept = json.loads(json.dumps(row["usable"]))
        usable.probe(row, lambda m: dict(ok=False, cause="too_large"), lambda: 0, 999)
        self.assertEqual(row["usable"], kept)
        usable.probe(row, lambda m: dict(ok=True) if m == "gpt-a" else dict(ok=False, cause="too_large"), lambda: 0, 999)
        self.assertTrue(row["usable"]["ok"])
        self.assertEqual({m["name"] for m in row["usable"]["models"]}, {"gpt-a", "glm-b"})
        result = usable.trial(lambda: dict(ok=False, cause="too_large"), lambda: 0, 999, 1)
        self.assertEqual(result["sent"], 0)  # nothing to keep

    def test_stored_size_refusals_are_forgotten(self):
        row = dict(usable=dict(ok=False, cause="too_large", models=[], history=[]))
        usable.normalize(row)
        self.assertIsNone(row["usable"])


class Caps(unittest.TestCase):
    def test_a_retest_asks_at_most_six_models(self):
        names = [f + "-%d" % i for f in ("gpt", "claude", "glm", "qwen", "kimi", "grok", "deepseek", "gemini") for i in range(5)]
        row = dict(base_url="https://relay.example/v1", models=names)
        asked = []
        usable.probe(row, lambda m: asked.append(m) or dict(ok=False, cause="server"), lambda: 0, 999)
        self.assertEqual(len(asked), 6)

    def test_fingerprinting_stops_at_six_models_or_thirty_requests(self):
        row = {}
        for i in range(FP_MODELS):
            reserve_fingerprint(row, "m%d" % i)
        with self.assertRaises(HttpError):
            reserve_fingerprint(row, "seventh")
        for _ in range(9):
            reserve_fingerprint(row, "m0")
        self.assertEqual(row["fp_today"]["requests"], 30)
        with self.assertRaises(HttpError):
            reserve_fingerprint(row, "m0")
        row["fp_today"]["day"] = "2000-01-01"
        reserve_fingerprint(row, "seventh")
        self.assertEqual(row["fp_today"]["requests"], 2)


class Marks(unittest.TestCase):
    def test_owner_marks_are_set_on_the_mac(self):
        from test_vault import Store, FakeCodec
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as folder:
            store = Store(Path(folder) / "vault", FakeCodec())
            store.path.mkdir(mode=0o700)
            store.init()
            a, b = record(), record()
            a["key"], b["key"] = secrets.token_hex(12) + "1111", secrets.token_hex(12) + "2222"
            with store.locked() as fd:
                vid, state = store.load(fd)
                state["items"] = {a["id"]: a, b["id"]: b} if "id" in a else {"a": a, "b": b}
                store.save(fd, vid, state)
            def tags():
                with store.locked() as fd:
                    return sorted(sorted(r.get("tags", [])) for r in store.load(fd)[1]["items"].values())
            self.assertEqual(production.tag_keys(store, {"1111", "2222"}, "同账号:甲"), {"changed": 2})
            production.tag_keys(store, {"1111"}, "付费")
            production.tag_keys(store, {"1111"}, "免费")
            self.assertEqual(tags(), [["免费", "同账号:甲"], ["同账号:甲"]])
            production.tag_keys(store, {"1111"}, "免费", remove=True)
            self.assertEqual(tags(), [["同账号:甲"], ["同账号:甲"]])
            with self.assertRaises(Exception):
                production.tag_keys(store, {"1111"}, "别的")


if __name__ == "__main__":
    unittest.main()
