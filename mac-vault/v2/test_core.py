"""离线回归：确认、发包、回写分别推进；含两个本机进程争用临时账本。"""
import json
import subprocess
import sys
import tempfile
import unittest
from dataclasses import replace
from datetime import timedelta
from pathlib import Path

from controller import Authority, Controller, NOW, TTL_NS
from core import (CONFLICT, STATEMENT, UNVERIFIED, FakeTransport, assess, frame_size,
                  instant, probe_for)
from demo import demo

HERE = Path(__file__).resolve().parent
A, B, M = "demo-a", "demo-b", "demo-enum"


def offline(event, args):
    if event.startswith("socket."):
        raise AssertionError("no socket or DNS in offline tests")


sys.addaudithook(offline)


class Tests(unittest.TestCase):
    def setUp(self):
        self.now = instant(NOW)
        self.tick = 500
        self.auth = Authority()
        self.fake = FakeTransport()
        self.book = self.open()

    def open(self, path=":memory:", fake=None, authority=None):
        b = Controller(authority or self.auth, lambda: self.now, fake or self.fake,
                       monotonic=lambda: self.tick, path=path)
        self.addCleanup(b.close)
        return b

    def confirm(self, b=None, entry=A, model=M, plan="strict-1"):
        b = b or self.book
        v, h = b.offer(entry, model, plan)
        return b.confirm(h, v["next_action"])

    def check_empty(self, b):
        self.assertEqual([(None, None)], b._db.execute(
            "SELECT completed,evidence FROM fixture_calls").fetchall())

    def test_display_and_two_clicks(self):
        b = self.book
        self.assertEqual(UNVERIFIED, b.review(A, M)["verdict"])
        first = b.run(self.confirm())
        self.assertEqual("retest", first["next_action"])
        self.assertEqual(first, b.review(A, M))
        self.assertEqual(1, len(self.fake.calls))
        self.assertEqual(UNVERIFIED, first["verdict"])
        result = b.run(self.confirm())
        self.assertEqual(CONFLICT, result["verdict"])
        self.assertEqual([3, 3], [r["observed"] for r in result["evidence"]])
        self.assertEqual([(0,), (1,)], b._db.execute("SELECT first_id FROM fixture_calls").fetchall())
        self.assertIsNone(result["next_action"])
        self.assertRaises(PermissionError, b.offer, A, M)
        self.assertEqual(2, len(self.fake.calls))

    def test_statement_separate(self):
        v = self.book.review(A, "demo-other")
        self.assertEqual(STATEMENT, v["statement"]["label"])
        self.assertEqual(UNVERIFIED, v["verdict"])
        self.assertIsNone(v["next_action"])
        self.assertIsNone(self.book.review(B, "demo-other")["statement"])
        self.assertFalse(self.fake.calls)

    def test_weak_or_single_conflict(self):
        b = self.open(fake=FakeTransport(("violate", "pass")))
        b.run(self.confirm(b))
        v = b.run(self.confirm(b))
        self.assertEqual(UNVERIFIED, v["verdict"])
        self.assertTrue(v["evidence"][1]["weak_self_match"])
        self.assertIsNone(v["next_action"])
        self.auth.revise(A, contract=False)
        v = self.book.run(self.confirm())
        self.assertEqual("undocumented_mismatch", v["evidence"][0]["check"])
        self.assertIsNone(v["next_action"])

    def test_fixed_only(self):
        self.assertRaises(TypeError, Controller, self.auth, lambda: self.now, lambda: None)
        self.assertRaises(ValueError, FakeTransport, ("redirect",))
        req = probe_for(M, "strict-1")
        for bad in (replace(req, prompt="other"), replace(req, fallback=True),
                    replace(req, retries=1), replace(req, max_output_tokens=17)):
            self.assertRaises(ValueError, self.fake._send, bad, "strict-1")
        self.assertFalse(self.fake.calls)
        for plan in ("strict-1", "strict-2"):
            req = probe_for(M, plan)
            self.assertLessEqual(frame_size(req), 192)
            self.assertEqual(16, req.max_output_tokens)
        self.assertNotIn(A, req.prompt + req.schema)

    def test_ambiguous_or_untrusted(self):
        req = probe_for(M, "strict-1")
        reply = self.fake._send(req, "strict-1")
        for changes in (dict(status=500), dict(status=429), dict(refusal="refused"),
                        dict(error="failed"), dict(strict_accepted=1), dict(finish="length"),
                        dict(input_tokens=True), dict(output_tokens=17), dict(input_tokens=193),
                        dict(body='{"n":true}', output_tokens=10),
                        dict(body='{"n":1,"n":2}', output_tokens=13)):
            e = assess(dict(reply, **changes), req, True)
            self.assertEqual("inconclusive", e["check"])
            self.assertNotIn("body", e)

    def test_failed_calls_no_retry(self):
        for mode in ("refuse", "oversize", "timeout"):
            fake = FakeTransport((mode,))
            b = self.open(fake=fake)
            v = b.run(self.confirm(b))
            self.assertIsNone(v["next_action"])
            self.assertEqual(1, v["day_calls"])
            self.assertEqual(1, len(fake.calls))
            self.assertEqual(UNVERIFIED, v["verdict"])

    def test_eligibility(self):
        for model in ("other", M.upper(), "", M + "\n", None):
            self.assertRaises(PermissionError, self.book.offer, A, model)
        self.assertRaises(PermissionError, self.book.offer, A, M, "custom")
        for diff in (dict(models=()), dict(models_state="unknown"), dict(generation=True),
                     dict(listed_at="bad"), dict(listed_at="2026-12-11T10:00:00Z"),
                     dict(listed_at="2026-12-12T10:00:01Z")):
            a = Authority()
            a.revise(A, **diff)
            self.assertRaises(PermissionError, self.open(authority=a).offer, A, M)
        self.auth.revise(A, models_state="partial")
        self.assertEqual("probe", self.book.review(A, M)["next_action"])
        self.assertFalse(self.fake.calls)

    def test_handles_once_and_owner_bound(self):
        b = self.book
        _, offer = b.offer(A, M)
        self.assertRaises(PermissionError, self.open().confirm, offer, "probe")
        self.assertRaises(PermissionError, b.confirm, offer, "retest")
        self.assertRaises(PermissionError, b.confirm, offer, "probe")
        self.assertRaises(PermissionError, b.reserve, object())
        h = self.confirm()
        r = b.reserve(h)
        self.assertRaises(PermissionError, b.reserve, h)
        p = b.dispatch(r)
        self.assertRaises(PermissionError, b.dispatch, r)
        b.finish(p)
        self.assertRaises(PermissionError, b.finish, p)
        self.assertEqual(1, len(self.fake.calls))

    def test_revocation_matrix(self):
        for change in (dict(active=False), dict(vault="other"), dict(subject="other"),
                       dict(device="other"), dict(account="other"), dict(route="other"),
                       dict(generation=2), dict(contract=False), dict(models=()), dict()):
            for sent in (False, True):
                with self.subTest(change=change, sent=sent):
                    auth, transport = Authority(), FakeTransport()
                    b = self.open(authority=auth, fake=transport)
                    handle = b.reserve(self.confirm(b))
                    if sent:
                        handle = b.dispatch(handle)
                    auth.revise(A, **change)
                    self.assertRaises(PermissionError, b.finish if sent else b.dispatch, handle)
                    self.check_empty(b)
                    self.assertEqual(int(sent), len(transport.calls))
                    self.assertEqual(1, b.review(B, M)["day_calls"])

    def test_reapproval_does_not_restore_intent(self):
        b = self.book
        h = self.confirm()
        self.auth.remove(A)
        self.auth.revise(A, active=True)
        self.assertRaises(PermissionError, b.run, h)
        self.assertFalse(self.fake.calls)

    def test_cancel(self):
        b = self.book
        r = b.reserve(self.confirm())
        b.cancel(r)
        self.assertRaises(PermissionError, b.dispatch, r)
        self.assertFalse(self.fake.calls)
        p = b.dispatch(b.reserve(self.confirm(entry=B)))
        b.cancel(p)
        self.assertRaises(PermissionError, b.finish, p)
        self.assertEqual(2, b.review(A, M)["day_calls"])
        self.assertFalse(b.review(B, M)["evidence"])

    def test_cutoff_every_stage(self):
        for n in range(4):
            fake = FakeTransport()
            b = self.open(fake=fake)
            _, handle = b.offer(A, M)
            steps = [lambda h: b.confirm(h, "probe"), b.reserve, b.dispatch, b.finish]
            for fn in steps[:n]:
                handle = fn(handle)
            self.tick += TTL_NS
            self.assertRaises(TimeoutError, steps[n], handle)
            self.assertRaises(PermissionError, steps[n], handle)
            self.assertEqual(int(n == 3), len(fake.calls))
            self.assertEqual(int(n >= 2), b.review(A, M)["day_calls"])
            if n >= 2:
                self.check_empty(b)

    def test_expiry_after_update_rolls_back_evidence(self):
        b = self.book
        p = b.dispatch(b.reserve(self.confirm()))
        def advance(sql):
            if sql.startswith("UPDATE fixture_calls SET evidence"):
                self.tick += TTL_NS
        b._db.set_trace_callback(advance)
        self.assertRaises(TimeoutError, b.finish, p)
        self.check_empty(b)

    def test_midnight(self):
        b = self.book
        r = b.reserve(self.confirm())
        self.now = instant("2026-12-13T08:00:00+08:00")
        self.assertRaises(PermissionError, b.dispatch, r)
        self.assertFalse(self.fake.calls)
        self.assertEqual(0, b.review(A, M)["day_calls"])
        self.assertEqual(1, b.run(self.confirm())["day_calls"])
        self.now = instant(NOW)
        self.assertIsNone(b.review(A, M)["next_action"])

    def test_shared_budget_not_shared_results(self):
        b = self.book
        b.run(self.confirm())
        for key in ((A, M, "strict-2"), (B, M), (A, "demo-pass")):
            self.assertFalse(b.review(*key)["evidence"])
        self.auth.revise(A, generation=2)
        self.assertFalse(b.review(A, M)["evidence"])
        self.assertIsNone(b.review(A, M)["next_action"])
        v = b.run(self.confirm(entry=B, plan="strict-2"))
        self.assertEqual(8, v["evidence"][0]["expected"])
        self.assertIsNone(b.review(A, "demo-pass")["next_action"])

    def test_reopen_after_reservation(self):
        with tempfile.TemporaryDirectory(dir=HERE) as tmp:
            path = str(Path(tmp) / "ledger")
            b = self.open(path)
            b.reserve(self.confirm(b))
            b.close()
            other = self.open(path)
            self.assertIsNone(other.review(A, M)["next_action"])
            self.assertFalse(other.review(A, M)["evidence"])
            self.assertEqual(1, other.review(B, M)["day_calls"])
            other.close()

    def test_process_contention(self):
        script = """
import sys
from controller import Authority, Controller, NOW
from core import FakeTransport
from test_core import offline
b = Controller(Authority(), lambda: NOW, FakeTransport(), path=sys.argv[1])
_, offer = b.offer(sys.argv[2], sys.argv[3])
h = b.confirm(offer, "probe")
print("ready", flush=True)
input()
try:
    b.reserve(h)
    print("won")
except PermissionError:
    print("blocked")
b.close()
"""
        for last in (False, True):
            with tempfile.TemporaryDirectory(dir=HERE) as tmp:
                path = str(Path(tmp) / "ledger")
                b = self.open(path)
                if last:
                    b.reserve(self.confirm(b, B))
                children = []
                try:
                    for model in (M, "demo-pass" if last else M):
                        p = subprocess.Popen([sys.executable, "-B", "-c", script, path, A, model],
                                             cwd=HERE, text=True, stdin=subprocess.PIPE,
                                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                        children.append(p)
                        self.assertEqual("ready\n", p.stdout.readline())
                    for p in children:
                        p.stdin.write("\n")
                        p.stdin.flush()
                    results = []
                    for p in children:
                        out, err = p.communicate(timeout=10)
                        self.assertEqual(0, p.returncode, err)
                        results.append(out.strip())
                    self.assertCountEqual(["won", "blocked"], results)
                    self.assertEqual(1 + int(last), b.review(A, M)["day_calls"])
                finally:
                    for p in children:
                        if p.poll() is None:
                            p.kill()
                            p.communicate()
                    b.close()

    def reminders(self):
        return self.book.reminders(A, {"new_api_quota": 5})

    def kinds(self):
        return [x["kind"] for x in self.reminders()["reminders"]]

    def test_usage_completion_only(self):
        b = self.book
        b.run(self.confirm())
        for action in ("refresh", "import", "probe", "view", "reveal"):
            self.assertRaises(ValueError, b.begin_use, A, action)
        self.auth.sink_available = False
        self.assertRaises(PermissionError, b.complete_use, b.begin_use(A, "copy"))
        self.assertIsNone(self.reminders()["last_used"])
        self.auth.sink_available = True
        for action in ("use", "copy"):
            op = b.begin_use(A, action)
            self.assertIn("idle", self.kinds())
            b.complete_use(op)
            self.assertRaises(PermissionError, b.complete_use, op)
            self.assertNotIn("idle", self.kinds())
            self.assertEqual(self.now, instant(self.reminders()["last_used"]))
            self.now += timedelta(days=30)
        self.assertIsNone(b.reminders(B)["last_used"])

    def test_usage_epoch_and_future(self):
        b = self.book
        b.complete_use(b.begin_use(A, "use"))
        self.now -= timedelta(seconds=1)
        self.assertIsNone(self.reminders()["last_used"])
        self.now += timedelta(seconds=1)
        stale = b.begin_use(A, "copy")
        self.auth.revise(A, generation=2)
        self.assertRaises(PermissionError, b.complete_use, stale)
        self.assertIsNone(self.reminders()["last_used"])
        self.assertEqual(["idle", "expiring"], self.kinds())
        self.auth.remove(A)
        self.assertRaises(PermissionError, b.reminders, A)
        self.assertRaises(PermissionError, b.begin_use, A, "use")

    def test_usage_malformed_and_expired(self):
        h = self.book.begin_use(A, "copy")
        self.tick += TTL_NS
        self.assertRaises(TimeoutError, self.book.complete_use, h)
        key = json.dumps(self.auth._entries[A].binding())
        for date in ("bad", "2026-12-13T10:00:00Z", None):
            self.book._db.execute("INSERT INTO fixture_usage VALUES(?,?,?)", (key, "use", date))
        self.assertIsNone(self.reminders()["last_used"])
        self.assertIn("idle", self.kinds())

    def test_date_isolation(self):
        self.assertEqual(["idle", "expiring", "low"], self.kinds())
        self.auth.revise(A, created_at="bad", expires_at=NOW)
        self.assertEqual(["expired"], self.kinds())
        self.auth.revise(A, created_at="2026-11-12T10:00:00Z", expires_at="bad")
        self.assertEqual(["idle"], self.kinds())
        self.auth.revise(A, created_at="2026-11-12T10:00:01Z", expires_at="2026-12-26T10:00:01Z")
        self.assertEqual([], self.kinds())
        self.auth.revise(A, created_at="2027-01-01T00:00:00Z", expires_at="2026-12-11T00:00:00Z")
        self.assertEqual(["expired"], self.kinds())

    def test_low_requires_bound_fresh_data(self):
        original = self.auth._quota[A]
        for diff in (dict(generation=2), dict(generation=True), dict(source="other"),
                     dict(state="unknown"), dict(state="unsupported"), dict(last_success=None),
                     dict(display="令牌剩余额度 0")):
            self.auth.observe(A, dict(original, **diff))
            self.assertNotIn("low", self.kinds())
        for at in ("2026-12-11T10:00:00Z", "2026-12-12T10:00:01Z", "bad", None,
                   "2026-12-12X10:00:00Z", "2026-12-12T10:00:00+00:78"):
            self.auth.observe(A, dict(original, last_success=dict(original["last_success"], at=at)))
            self.assertNotIn("low", self.kinds())
        for value in ("0", "-1", "6", "令牌额度无限", "令牌剩余额度 0 USD",
                      "令牌剩余额度 ٠", "令牌剩余额度 1.0", "令牌剩余额度 6", "令牌剩余额度 0"):
            self.auth.observe(A, dict(original, display=value, last_success=dict(display=value, at=NOW)))
            self.assertEqual(value == "令牌剩余额度 0", "low" in self.kinds())

    def test_public_contract(self):
        doc = demo()
        self.assertEqual(doc, demo())
        raw = json.dumps(doc, ensure_ascii=False)
        for word in ("subject", "device", "account", "route", "generation", "prompt", "handle",
                     "fixture-owner", "真的", "偷换", "body", "http", "key", "credential"):
            self.assertNotIn(word, raw)
        self.assertTrue(doc["synthetic"])
        self.assertEqual("vault.demo.v2.1", doc["schema"])
        self.assertEqual(2, doc["calls"])
        self.assertEqual([UNVERIFIED, UNVERIFIED, CONFLICT, UNVERIFIED],
                         [x["verdict"] for x in doc["checks"]])


if __name__ == "__main__":
    unittest.main()
