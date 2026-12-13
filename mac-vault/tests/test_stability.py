"""Repeated-request stability: counting, grading, caps, size limits, and nothing on a timer. Fake wires only."""
import io
import unittest
from contextlib import redirect_stdout

import production
import test_v7
import usable
from test_usable import answer, record
from v5_checks import CAP, Call, check, complete
from vault import HttpError
from vault_upstream import RefreshGuard


def trial(*results):
    queue = list(results)
    return usable.trial(lambda: queue.pop(0), lambda: 0, 1000, 9), queue


def ok(ms=100):
    return dict(ok=True, first_ms=ms)


def no(cause, began=False):
    return dict(ok=False, cause=cause, began=began)


class Grading(unittest.TestCase):
    def test_five_runs_are_counted_and_graded(self):
        for results, want, counts in (
                ([ok()] * 5, "stable", (5, 5, 0)),
                ([ok()] * 4 + [no("timeout")], "mostly", (4, 5, 0)),
                ([ok(), no("timeout", True), ok(), no("network", True), no("server")], "flaky", (2, 5, 2)),
                ([ok(), no("rate_limited"), no("rate_limited"), no("rate_limited"), ok()], "limited", (2, 5, 0)),
                ([no("server")] * 5, "down", (0, 5, 0))):
            out, left = trial(*results)
            self.assertEqual((out["grade"], (out["ok"], out["sent"], out["breaks"]), left), (want, counts, []), results)

    def test_a_high_success_rate_is_not_called_throttled(self):
        models = [dict(name=str(i), grade="stable", ok=5, sent=5, limited=0, breaks=0, at="1") for i in range(5)]
        models.append(dict(name="k", grade="limited", ok=3, sent=5, limited=2, breaks=0, at="1"))
        out = usable.summary(models)
        self.assertEqual((out["title"], out["ok"], out["sent"]), ("偶尔断", 28, 30))
        row = record()
        row["stability"] = dict(grade="limited", title="限流频繁", models=models)
        usable.normalize(row)
        self.assertEqual(row["stability"]["title"], "偶尔断")

    def test_a_refusal_that_cannot_change_stops_early(self):
        for cause in ("region", "not_open", "arrears", "key_invalid"):
            out, left = trial(no(cause), *[ok()] * 4)
            self.assertEqual((out["grade"], out["sent"], len(left)), ("blocked", 1, 4), cause)
        self.assertEqual(trial(no("region"), *[ok()] * 4)[0]["title"], "当前地区不可用")

    def test_never_more_than_five_and_none_past_the_deadline(self):
        asked, clock = [], [0]

        def slow():
            asked.append(1)
            clock[0] += 9
            return ok()
        out = usable.trial(slow, lambda: clock[0], 40, 9)
        self.assertEqual((usable.RUNS, out["sent"], len(asked)), (5, 4, 4))
        self.assertLess(clock[0], 40)

    def test_key_verdict_sets_region_aside(self):
        models = [dict(name="a", grade="stable", ok=5, sent=5, limited=0, breaks=0, at="1"),
                  dict(name="b", grade="blocked", ok=0, sent=1, limited=0, breaks=0, at="2")]
        out = usable.summary(models)
        self.assertEqual((out["grade"], out["ok"], out["sent"], out["blocked"]), ("stable", 5, 5, 1))
        models.append(dict(name="c", grade="down", ok=0, sent=5, limited=0, breaks=0, at="3"))
        self.assertEqual(usable.summary(models)["grade"], "flaky")


class TooLarge(unittest.TestCase):
    """413 is a size limit: not a dead key, not a dropped line, and never probed for."""

    def test_recognised_and_remembered_from_an_ordinary_request(self):
        row = record()
        for reply in ((413, {}), (400, {"error": {"message": "Request Entity Too Large"}})):
            out = complete(Call(row, lambda *a: reply, RefreshGuard(None, 5)), "m", "hi", CAP, lambda _: True)
            self.assertEqual((out["cause"], row["size_limit"]["model"]), ("too_large", "m"))
        usable.note(row, "m", True, 1, 2)
        usable.note(row, "m", False, cause="too_large")
        self.assertEqual((row["usable"]["ok"], [m["name"] for m in row["usable"]["models"]]), (True, ["m"]))

    def test_it_is_not_counted_as_a_drop(self):
        out, _ = trial(ok(), ok(), no("too_large"), ok(), ok())
        # v32: a size refusal is recorded as a size limit only; it is neither a try nor a verdict on the line.
        self.assertEqual((out["grade"], out["breaks"], out["sent"], out["ok"]), ("unknown", 0, 2, 2))
        self.assertNotIn(usable.summary([dict(out, name="m")])["grade"], ("flaky", "down"))

    def test_probe_requests_stay_small(self):
        sent = []

        def send(row, path, payload, guard):
            if payload:
                sent.append(len(str(payload)))
            return (200, {"data": [{"id": "glm-x"}]}) if payload is None else answer(model="glm-x")
        row = record(models=["glm-x"])
        usable.note(row, "glm-x", True, 1, 2)
        call = Call(row, send, RefreshGuard(None, 60))
        call.timeline = True
        check(row, call, ["stability"], "glm-x", lambda _: True)
        self.assertEqual(len(sent), 5)
        self.assertLess(max(sent), 300)


class Planning(unittest.TestCase):
    def proven(self, host, names, failed=(), models=None):
        row = record(host, models=models or names)
        row["usable"] = usable.record([dict(name=n, first_ms=i, at="2026-01-01T00:00:00+00:00")
                                       for i, n in enumerate(names)], list(failed))
        return row

    def test_one_per_family_capped_and_only_for_relays_and_the_aggregator(self):
        relay = self.proven("relay.example", ["glm-a", "glm-b", "qwen-a", "kimi-a", "grok-a", "gpt-a", "claude-a", "doubao-a"])
        planned = usable.plan(relay)
        self.assertEqual((len(planned), "glm-b" in planned), (usable.PLAN, False))
        for host in ("api.deepseek.com", "api.openai.com", "discovery-api.intern-ai.org.cn"):
            self.assertEqual(usable.plan(self.proven(host, ["m"])), [], host)
        router = self.proven("openrouter.ai", ["x-ai/grok-4.7", "deepseek/d-1"],
                             [("anthropic/claude-haiku", "region"), ("openai/gpt-mini", "region")],
                             models=["x-ai/grok-4.7", "deepseek/d-1", "anthropic/claude-haiku", "openai/gpt-mini"])
        self.assertEqual(usable.plan(router), ["anthropic/claude-haiku", "openai/gpt-mini", "x-ai/grok-4.7", "deepseek/d-1"])
        unlisted = self.proven("openrouter.ai", ["x-ai/grok-4.7"])
        unlisted["models"] = []
        self.assertEqual(usable.plan(unlisted)[:2], list(usable.REGION_SAMPLES))
        dead = record("relay.example", models=["m"])
        dead["usable"] = usable.record([], [("m", "key_invalid")])
        self.assertEqual(usable.plan(dead), [])


class OnlyOnRequest(unittest.TestCase):
    def setUp(self):
        f = test_v7.Directory()
        self.addCleanup(f.doCleanups)
        f.setUp()
        self.api, self.auth, self.store = f.api, f.auth, f.store
        with f.store.locked() as fd:
            vid, state = f.store.load(fd)
            row = next(r for r in state["items"].values() if "good.example" in r["base_url"])
            for other in state["items"].values():
                other["source"] = "x"
            row.update(source="v5", models=["glm-x"])
            usable.note(row, "glm-x", True, 10, 20)
            f.store.save(fd, vid, state)
        self.ident, self.paid = row["id"], []

        def send(row, path, payload, guard):
            if payload is None:
                return 404, {}
            self.paid.append(payload["model"])
            return answer(model="glm-x")
        self.api.send = send

    def post(self, **body):
        return self.api.call("POST", "/v2/items/%s/check" % self.ident, self.auth, body)

    def test_timer_overview_and_balance_checks_send_nothing(self):
        for _ in range(3):
            self.api.refresh_due()
        self.api.call("GET", "/v2/overview", self.auth, {})
        self.post(what=["quota"])
        self.assertEqual(self.paid, [])

    def test_one_tap_is_five_requests_of_a_planned_model(self):
        item = self.post(what=["stability"], model="glm-x")["item"]
        self.assertEqual((self.paid, item["stability"]["ok"], item["stability"]["title"]), (["glm-x"] * 5, 5, "稳定"))
        self.assertEqual(item["stability_plan"], ["glm-x"])
        for body in (dict(what=["stability"]), dict(what=["stability"], model="not-planned"),
                     dict(what=["stability", "quota"], model="glm-x")):
            with self.assertRaises(HttpError):
                self.post(**body)
        self.assertEqual(len(self.paid), 5)

    def test_command_line_reports_each_model(self):
        out = io.StringIO()
        with redirect_stdout(out):
            production.test_stability(self.store, service=self.api)
        self.assertIn("最多 5 次请求", out.getvalue())
        self.assertIn("glm-x：稳定 5/5", out.getvalue())
        self.assertEqual(len(self.paid), 5)


if __name__ == "__main__":
    unittest.main()
