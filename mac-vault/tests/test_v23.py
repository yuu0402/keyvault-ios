"""Each review finding reproduced with fake data: no network, disposable vaults."""
import secrets
import io
import json
import re
import threading
import unittest
from contextlib import redirect_stdout
from pathlib import Path

import production
import test_v7
import usable
from test_usable import answer, record, sse, stream
from v5_checks import CAP, Call, chat_route, check, complete, read_stream, short_verdict
from v5_state import routes, upgrade
from vault import HttpError
from vault_upstream import RefreshGuard

ROOT = Path(__file__).resolve().parents[2]
FIXED = "Reply only with the integer: (17*9-13)/20."


def ask(reply, provider="other", host="relay.example", model="m"):
    row = record(host, provider=provider)
    return complete(Call(row, lambda *_: reply, RefreshGuard(None, 5)), model, "x", CAP, lambda _: True)


def chat(finish, **message):
    return 200, {"choices": [{"message": message, "finish_reason": finish}]}


class Success(unittest.TestCase):
    """3: only an allowed ending with real content is a working line."""

    def test_only_allowed_endings_with_content(self):
        for reply, cause in ((chat("content_filter", content="x"), "filtered"),
                             (chat("error", content="x"), "incomplete"),
                             (chat(None, content="x"), "empty"),
                             (chat("stop", content="  "), "empty"),
                             (chat("stop", content="", reasoning_content="  "), "empty")):
            out = ask(reply)
            self.assertEqual((out["ok"], out["cause"]), (False, cause), reply)
        self.assertTrue(ask(chat("length", content="", reasoning_content="hm"))["ok"])

    def test_responses_failed_cancelled_and_empty_reasoning(self):
        base = dict(output=[{"type": "reasoning", "summary": []}])
        for extra in (dict(status="failed"), dict(status="cancelled"), dict(status="completed"),
                      dict(status="incomplete", incomplete_details={"reason": "content_filter"})):
            out = ask((200, dict(base, **extra)), host="api.perplexity.ai", model="a/b")
            self.assertFalse(out["ok"], extra)
        spent = dict(status="incomplete", incomplete_details={"reason": "max_output_tokens"},
                     output=[{"type": "reasoning", "summary": [{"text": "thinking"}]}])
        self.assertTrue(ask((200, spent), host="api.perplexity.ai", model="a/b")["ok"])

    def test_stream_errors_after_thinking(self):
        think = {"choices": [{"delta": {"reasoning_content": "hm"}}]}
        anth = [{"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "hm"}}]
        for events, is_anth in (([think, {"error": {"message": "boom"}}], False),
                                ([think, {"choices": [{"delta": {}, "finish_reason": "content_filter"}]}, b"[DONE]"], False),
                                (anth + [{"type": "error", "message": "overloaded"}], True),
                                ([{"type": "response.reasoning.delta", "delta": "hm"},
                                  {"type": "response.failed", "response": {"status": "failed"}}], False),
                                ([{"type": "response.cancelled", "response": {}}], False),
                                ([{"type": "response.reasoning.delta", "delta": ""},
                                  {"type": "response.completed", "response": {}}], False)):
            guard = RefreshGuard(None, 5)
            guard.stream_started = guard.clock()
            try:
                result = read_stream(sse(*events), guard, is_anth)
            except ValueError:
                continue
            self.assertFalse(ask((200, result), "anthropic" if is_anth else "other")["ok"], events)


class Causes(unittest.TestCase):
    """5: the site's code decides before its wording."""

    def test_structured_codes_first(self):
        table = [
            # V39: a busy answer is never read as out of money, whatever words or code came with it.
            (429, {"error": {"type": "insufficient_quota", "message": "You exceeded your current quota"}}, "rate_limited"),
            (429, {"error": {"code": "insufficient_quota", "message": "rate limit"}}, "rate_limited"),
            (503, {"error": {"message": "upstream authentication failed: invalid api key"}}, "server"),
            (502, {"error": {"code": "invalid_api_key", "message": "bad upstream"}}, "server"),
            (503, {"error": {"code": "model_not_found", "message": "no channel"}}, "no_model"),
            (400, {"error": {"type": "invalid_request_error", "message": "Unsupported parameter: max_tokens is not supported with this model"}}, "bad_request"),
            (400, {"error": {"code": "unsupported_parameter", "message": "x not supported"}}, "bad_request"),
            (400, {"error": {"type": "invalid_request_error", "message": "Your credit balance is too low"}}, "arrears"),
            (429, {"code": "1113", "message": "x"}, "rate_limited"),
            (400, {"error": {"message": "authentication flag is not allowed"}}, "bad_request"),
            (401, {"error": {"message": "nope"}}, "denied"),
            (404, {"error": {"code": "ModelNotOpen", "message": "x"}}, "not_open"),
            (402, {"error": {"type": "billing_error", "message": "plan tokens used up"}}, "quota_used")]
        for status, body, cause in table:
            self.assertEqual(ask((status, body))["cause"], cause, (status, body))


class History(unittest.TestCase):
    """4: what worked before is not what works now."""

    def row(self, models=("glm-new", "glm-old"), proven=("glm-old",)):
        row = record(models=list(models))
        row["usable"] = usable.record([dict(name=n, first_ms=50, ms=60, at="2026-01-01T00:00:00+00:00")
                                       for n in proven], [])
        return row

    def test_revoked_beats_every_success(self):
        row = record(models=["glm-a", "gpt-b", "claude-c"])
        out = usable.probe(row, lambda m: dict(ok=False, cause="revoked") if m.startswith("gpt")
                           else dict(ok=True, first_ms=1, latency_ms=2), lambda: 0, 100)
        self.assertEqual((out["ok"], out["cause"], out["models"]), (False, "revoked", []))
        self.assertTrue(out["history"])
        self.assertEqual(usable.preferred(row, "none"), "none")

    def test_a_503_retest_is_not_a_success_and_keeps_the_old_time(self):
        row = self.row(("glm-old",))
        out = usable.probe(row, lambda m: dict(ok=False, cause="server"), lambda: 0, 100)
        self.assertEqual((out["ok"], out["cause"], out["models"]), (False, "server", []))
        self.assertEqual(out["history"][0]["at"], "2026-01-01T00:00:00+00:00")

    def test_a_model_the_site_dropped_is_not_preferred(self):
        row = self.row(("glm-new",))
        self.assertEqual(usable.preferred(row, "glm-new"), "glm-new")
        asked = []
        usable.probe(row, lambda m: asked.append(m) or dict(ok=True, first_ms=9, latency_ms=9), lambda: 0, 100)
        self.assertEqual(asked, ["glm-new"])
        row = self.row()
        row["models"] = ["glm-new"]
        usable.forget_unlisted(row)
        self.assertEqual((row["usable"]["ok"], row["usable"]["history"][0]["name"]), (False, "glm-old"))

    def test_a_partial_list_drops_nothing(self):
        row = record(provider="anthropic", models=["claude-old"])
        row["usable"] = usable.record([dict(name="claude-old", first_ms=1, ms=2, at="2026-01-01T00:00:00+00:00")], [])

        def send(row, path, payload, guard):
            if payload is None:
                return 200, {"data": [{"id": "claude-new"}], "has_more": True, "last_id": "bad cursor"}
            return 200, {"content": [{"type": "text", "text": "OK"}], "stop_reason": "end_turn"}
        call = Call(row, send, RefreshGuard(None, 40))
        call.timeline = True
        check(row, call, ["usable"], None, lambda _: True)
        self.assertEqual(row["models"], ["claude-new", "claude-old"])
        self.assertIn("claude-old", [m["name"] for m in row["usable"]["models"]])

    def test_successes_carried_over_by_v21_become_history_without_requests(self):
        row = record()
        row["usable"] = dict(ok=True, models=[dict(name="kept", at="2026-01-01T00:00:00+00:00"), dict(name="carried")],
                             failed=[dict(name="carried", cause="rate_limited")])
        upgrade(dict(items={row["id"]: row}, settings={}))
        self.assertEqual([m["name"] for m in row["usable"]["models"]], ["kept"])
        self.assertEqual([m["name"] for m in row["usable"]["history"]], ["carried"])
        row["usable"] = dict(ok=True, models=[dict(name="carried")], failed=[dict(name="carried", cause="rate_limited")])
        usable.normalize(row)
        self.assertEqual((row["usable"]["ok"], row["usable"]["cause"]), (False, "rate_limited"))

    def test_retest_refreshes_the_catalog_first(self):
        row, sent = record(models=["glm-old"]), []

        def send(row, path, payload, guard):
            sent.append((path, payload and payload["model"]))
            if payload is None:
                return 200, {"data": [{"id": "glm-new"}]}
            return answer(model="glm-new")
        call = Call(row, send, RefreshGuard(None, 40))
        call.timeline = True
        check(row, call, ["usable"], None, lambda _: True)
        self.assertEqual(sent, [("/v1/models", None), ("/v1/chat/completions", "glm-new")])
        self.assertEqual((row["models"], row["usable"]["sent"]), (["glm-new"], 1))


class Verdicts(unittest.TestCase):
    """6: judged with the thinking flags still on, against the cap that was really asked."""

    def reply(self, tokens, **message):
        return 200, {"model": "gpt-x", "usage": {"prompt_tokens": 20, "completion_tokens": tokens},
                     "choices": [{"message": message, "finish_reason": "stop"}]}

    def test_thinking_then_stop_with_52_tokens_is_not_suspicious(self):
        for reply, verdict in ((self.reply(52, content="7", reasoning_content="17*9"), "match"),
                               (self.reply(52, content="7"), "suspect"),
                               (self.reply(30, content="", reasoning_content="hm"), "insufficient")):
            out = ask(reply, model="gpt-x")
            self.assertEqual(short_verdict(out, "gpt-x", True)[0], verdict, reply)
        hidden = self.reply(52, content="7")
        hidden[1]["usage"]["completion_tokens_details"] = {"reasoning_tokens": 48}
        self.assertEqual(short_verdict(ask(hidden, model="gpt-x"), "gpt-x", True)[0], "match")


class NoDuplicates(unittest.TestCase):
    """2: one paid request per model, however the write-back goes."""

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
            row.update(source="v5", models=["gpt-4o-mini"])
            row.pop("usable", None)
            f.store.save(fd, vid, state)
        self.ident, self.paid, self.during = row["id"], [], lambda row: None

        def send(row, path, payload, guard):
            if payload is None:
                return 404, {}
            self.paid.append(payload["model"])
            with guard.sending("x"):
                pass
            self.during(row)
            return answer("OK", "gpt-4o-mini")
        self.api.send = send

    def edit(self, **changes):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            state["items"][self.ident].update(changes)
            self.store.save(fd, vid, state)

    def run_cli(self):
        out = io.StringIO()
        with redirect_stdout(out):
            production.probe_usable(self.store, service=self.api)
        return out.getvalue()

    def stored(self):
        with self.store.locked() as fd:
            return self.store.load(fd)[1]

    def test_a_concurrent_balance_write_does_not_cause_a_second_request(self):
        self.during = lambda row: self.edit(watch_at=123.0, note="余额刷新刚改过")
        self.assertIn("能用", self.run_cli())
        self.assertEqual(self.paid, ["gpt-4o-mini"])
        row = self.stored()["items"][self.ident]
        self.assertEqual((row["note"], row["usable"]["ok"]), ("余额刷新刚改过", True))
        self.assertEqual(self.stored().get("probing"), {})

    def test_a_changed_key_fails_without_resending(self):
        self.during = lambda row: self.edit(key="sk-" + secrets.token_hex(16))
        self.assertIn("请求已发出，不重发", self.run_cli())
        self.assertEqual(self.paid, ["gpt-4o-mini"])

    def test_a_second_probe_of_the_same_key_is_refused_while_one_runs(self):
        inside = []

        def again(row):
            try:
                self.api.call("POST", "/v2/items/%s/check" % self.ident, self.auth, {"what": ["usable"]})
            except HttpError as error:
                inside.append(error.status)
        self.during = again
        self.run_cli()
        self.assertEqual((inside, self.paid), ([429], ["gpt-4o-mini"]))

    def test_phone_speed_test_judges_before_dropping_the_thinking_flags(self):
        self.api.send = lambda *a: (200, {"model": "gpt-4o-mini", "usage": {"prompt_tokens": 20, "completion_tokens": 52},
            "choices": [{"message": {"content": "7", "reasoning_content": "17*9"}, "finish_reason": "stop"}]})
        out = self.api.call("POST", "/v2/items/%s/test" % self.ident, self.auth,
                            {"model": "gpt-4o-mini", "prompt": FIXED, "max_tokens": CAP})
        self.assertEqual(out["verdict"], "match")
        self.assertFalse({"reasoned", "think_only", "cause"} & set(out))

    def test_the_balance_timer_never_sends_a_model_request(self):
        self.api.refresh_due()
        self.assertEqual(self.paid, [])


class Limits(unittest.TestCase):
    """1: the screens state what is really sent."""

    def test_app_and_mac_agree_on_the_limits(self):
        swift = (ROOT / "ios-vault/Vault/Core/Logic.swift").read_text()
        value = lambda name: int(re.search(r"static let %s = (\d+)" % name, swift)[1])
        self.assertEqual((value("testCap"), value("probeModels"), value("customCap")), (CAP, usable.LIMIT, 1024))
        for screen in ("Tools.swift", "Detail.swift"):
            text = (ROOT / "ios-vault/Vault/UI" / screen).read_text()
            self.assertNotRegex(text, r"≤ 24 token|24 : 256|很小的请求")

    def test_no_request_starts_that_cannot_finish(self):
        row, clock = record(models=["glm-a", "gpt-b", "qwen-c", "kimi-d"]), [0]

        def slow(model):
            clock[0] += usable.REQUEST_SECONDS
            return dict(ok=True, first_ms=1, latency_ms=1)
        out = usable.probe(row, slow, lambda: clock[0], 50)
        self.assertEqual(out["sent"], 3)
        self.assertLess(clock[0], 50)


class Routes(unittest.TestCase):
    """7: copied configs follow the Mac's routes. Minor: one family table."""

    def test_perplexity_routes_are_published(self):
        row = record("api.perplexity.ai")
        self.assertEqual(routes(row), {"plain": {"path": "/chat/completions", "style": "openai"},
                                       "named": {"path": "/v1/responses", "style": "responses"}})
        self.assertIsNone(routes(record()))
        self.assertEqual(chat_route(row, "sonar")[0], "/chat/completions")

    def test_one_family_table(self):
        swift = (ROOT / "ios-vault/Vault/Core/Logic.swift").read_text()
        block = swift[swift.index("private static let table"):]
        block = block[:block.index("\n    ]")]
        theirs = [(ident, tuple(re.findall(r'"([^"]+)"', body)))
                  for ident, body in re.findall(r'\("(\w+)", "[^"]+", \[([^\]]*)\]\)', block)]
        self.assertEqual(theirs, [(i, tuple(p)) for i, p in usable.FAMILY])
        self.assertEqual([usable.family(n) for n in ("sonar-pro", "perplexity/sonar", "o3-mini", "o1x", "a/glm-5:free")],
                         ["sonar", "sonar", "gpt", "other", "glm"])


if __name__ == "__main__":
    unittest.main()
