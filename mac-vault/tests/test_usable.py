"""Real usability: reasoning-only replies, honest reasons, proven models, vendor paths. No network."""
import secrets
import io
import json
import socket
import unittest
from contextlib import nullcontext, redirect_stdout
from unittest.mock import MagicMock, patch

import production
import test_v7
import usable
from v5_checks import CAP, HTTPS, Call, chat_route, check, complete, read_stream
from v5_state import edit, upgrade
from vault_upstream import RefreshGuard


def record(host="relay.example", models=(), provider="other"):
    state = dict(items={}, settings={})
    row = edit(state, dict(label="假站", provider=provider, base_url="https://" + host,
                           api_key="sk-" + secrets.token_hex(16)))
    upgrade(dict(items={row["id"]: row}))
    row["models"] = list(models)
    return row


def sse(*events):
    return io.BytesIO(b"".join(b"data: " + (e if isinstance(e, bytes) else json.dumps(e).encode()) + b"\n\n"
                               for e in events))


def stream(events, anth=False):
    guard = RefreshGuard(None, 5)
    guard.stream_started = guard.clock()
    return read_stream(sse(*events), guard, anth), guard


def answer(text="OK", model="m"):
    return 200, {"model": model, "usage": {}, "choices": [{"message": {"content": text}, "finish_reason": "stop"}]}


def ask(row, reply, model="m", stream_=False):
    call = Call(row, lambda *a: reply, RefreshGuard(None, 5))
    call.stream = stream_
    return complete(call, model, "Reply 1", CAP, lambda _: True)


class ReasoningOnly(unittest.TestCase):
    def test_thinking_without_text_passes(self):
        openai = [{"choices": [{"delta": {"reasoning_content": "hm"}}]},
                  {"choices": [{"delta": {}, "finish_reason": "length"}]}, b"[DONE]"]
        anthropic = [{"type": "message_start", "message": {"model": "m"}},
                     {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "hm"}},
                     {"type": "message_delta", "delta": {"stop_reason": "max_tokens"}}, {"type": "message_stop"}]
        for events, anth in ((openai, False), (anthropic, True)):
            result, guard = stream(events, anth)
            self.assertTrue(result["think_only"])
            self.assertIsInstance(guard.first_ms, int)
            out = ask(record(provider="anthropic" if anth else "other"), (200, result), stream_=True)
            self.assertTrue(out["ok"] and out["think_only"])
        with self.assertRaises(ValueError):
            stream([b"[DONE]"])

    def test_the_cap_leaves_room_to_think(self):
        sent = []

        def send(row, path, payload, guard):
            sent.append(payload)
            return answer()
        complete(Call(record(), send, RefreshGuard(None, 5)), "m", "x", CAP, lambda _: True)
        self.assertEqual((CAP, sent[0]["max_tokens"]), (512, 512))


class HonestReasons(unittest.TestCase):
    def test_each_failure_names_itself(self):
        table = [
            (401, {"error": {"message": "API key has been revoked."}}, "revoked"),
            (403, {"code": "GROUP_NOT_ALLOWED"}, "group_revoked"),
            (401, {"error": {"message": "Invalid token"}}, "key_invalid"),
            (403, {"code": "INSUFFICIENT_BALANCE"}, "arrears"),
            (400, {"error": {"message": "Your credit balance is too low"}}, "arrears"),
            (400, {"error": {"type": "Arrearage", "message": "overdue-payment"}}, "arrears"),
            (402, {"error": {"message": "plan tokens used up"}}, "quota_used"),
            (200, {"base_resp": {"status_code": 1008, "status_msg": "insufficient balance"}}, "upstream_broke"),
            (200, {"stream_error": '{"status_code": 1008, "status_msg": "insufficient balance"}'}, "upstream_broke"),
            (429, {"error": {"message": "Channel rate limit reached"}}, "rate_limited"),
            (403, {"error": {"message": "This model is not available in your region."}}, "region"),
            (404, {"error": {"code": "ModelNotOpen", "message": "has not activated the model"}}, "not_open"),
            (404, {"error": {"code": "model_not_found"}}, "no_model"),
            (500, {}, "server"), (200, {"stream_error": "empty"}, "empty")]
        for status, body, cause in table:
            out = ask(record(), (status, body))
            self.assertEqual(out["cause"], cause, body)
            self.assertNotIn("连不上", out["message"])

    def test_timeout_and_network_differ(self):
        for error, cause in ((socket.timeout(), "timeout"), (OSError(), "network")):
            call = Call(record(), MagicMock(side_effect=error), RefreshGuard(None, 5))
            self.assertEqual(complete(call, "m", "x", CAP, lambda _: True)["cause"], cause)

    def test_error_bodies_are_read_for_every_refusal_but_not_redirects(self):
        row = record()
        for status, reads in ((400, 1), (429, 1), (503, 1), (302, 0)):
            connection = MagicMock()
            res = connection.getresponse.return_value.__enter__.return_value
            res.status = status
            res.getheader.side_effect = lambda name, default=None: default
            res.read.return_value = b'{"error":{"message":"x"}}'
            with patch("v5_checks.proxy_dns_guard"), patch("v5_checks.DiodosHTTPS", return_value=connection):
                HTTPS(lambda: 1)(row, "/v1/models", None, RefreshGuard(lambda _: nullcontext(), 5))
            self.assertEqual(res.read.call_count, reads, status)


class Perplexity(unittest.TestCase):
    def test_stream_without_done_is_complete_only_for_this_vendor(self):
        events = [{"choices": [{"delta": {"content": "OK"}}]}, {"choices": [{"delta": {}, "finish_reason": "stop"}]}]
        guard = RefreshGuard(None, 5)
        guard.stream_started, guard.eof_ends = guard.clock(), True
        self.assertEqual(read_stream(sse(*events), guard, False)["choices"][0]["message"]["content"], "OK")
        with self.assertRaises(ValueError):
            stream(events)
        guard.eof_ends = True
        with self.assertRaises(ValueError):  # cut off before any finish is still a failure
            read_stream(sse(events[0]), guard, False)

    def test_paths_by_model(self):
        row = record("api.perplexity.ai")
        self.assertEqual(chat_route(row, "sonar-pro"), ("/chat/completions", "openai"))
        self.assertEqual(chat_route(row, "anthropic/claude-haiku-5-5"), ("/v1/responses", "responses"))
        self.assertEqual(chat_route(record(), "sonar"), ("/v1/chat/completions", "openai"))

    def test_responses_round_trip_and_allowlist(self):
        row, sent = record("api.perplexity.ai"), []
        done = {"model": "anthropic/claude-haiku-5-5", "status": "completed",
                "output": [{"type": "message", "content": [{"type": "output_text", "text": "OK"}]}]}

        def send(row, path, payload, guard):
            sent.append((path, sorted(payload)))
            return 200, done
        out = complete(Call(row, send, RefreshGuard(None, 5)), "anthropic/claude-haiku-5-5", "x", CAP, lambda _: True)
        self.assertEqual((out["ok"], out["reply"], sent[0]),
                         (True, "OK", ("/v1/responses", ["input", "max_output_tokens", "model"])))
        guard = RefreshGuard(lambda _: nullcontext(), 5)
        with patch("v5_checks.proxy_dns_guard", side_effect=OSError("stop here")):
            for path in ("/chat/completions", "/v1/responses"):
                with self.assertRaises(OSError):
                    HTTPS(lambda: 1)(row, path, {"model": "sonar", "input": [{"content": "x"}]}, guard)
            with self.assertRaises(ValueError):
                HTTPS(lambda: 1)(record(), "/v1/responses", None, guard)


class Remembering(unittest.TestCase):
    def test_probe_finds_one_per_family_and_reports_the_fast_one_first(self):
        row = record(models=["claude-haiku", "claude-opus", "glm-a", "glm-b", "MiniMax-M3", "text-embedding-3"])
        asked = []

        def reply(model):
            asked.append(model)
            if model.startswith("MiniMax"):
                return dict(ok=False, cause="upstream_broke")
            return dict(ok=model != "glm-a", cause="no_model", first_ms=900 if "claude" in model else 100, latency_ms=999)
        out = usable.probe(row, reply, lambda: 0, 60)
        self.assertEqual([m["name"] for m in out["models"]], ["glm-b", "claude-haiku"])
        self.assertTrue(out["ok"])
        self.assertNotIn("text-embedding-3", asked)
        self.assertNotIn("claude-opus", asked)
        self.assertEqual(usable.preferred(row, "MiniMax-M3"), "glm-b")
        self.assertIn("MiniMax-M3", [f["name"] for f in out["failed"]])

    def test_the_telling_cause_names_a_dead_key(self):
        row = record(models=["a-1", "gpt-b", "glm-c"])
        out = usable.probe(row, lambda m: dict(ok=False, cause="key_invalid"), lambda: 0, 60)
        self.assertEqual((out["ok"], out["title"], out["action"]), (False, "Key 已失效", "换 Key"))

    def test_a_key_that_cannot_list_models_still_gets_a_reason(self):
        row = record()
        out = usable.probe(row, lambda m: dict(ok=False, cause="arrears"), lambda: 0, 60)
        self.assertEqual((out["ok"], out["title"], out["action"]), (False, "账户欠费", "充值"))

    def test_manual_tests_update_the_record(self):
        row = record()
        usable.note(row, "a", True, 200, 300)
        usable.note(row, "b", True, 100, 150)
        self.assertEqual(usable.preferred(row, ""), "b")
        usable.note(row, "b", False, cause="rate_limited")
        # v23: a busy failure is not a success this time; the earlier one is kept as history.
        self.assertEqual([m["name"] for m in row["usable"]["models"]], ["a"])
        self.assertEqual([m["name"] for m in row["usable"]["history"]], ["b"])
        usable.note(row, "b", False, cause="not_open")
        self.assertEqual(usable.preferred(row, ""), "a")
        usable.note(row, "a", False, cause="revoked")
        self.assertEqual((row["usable"]["ok"], row["usable"]["title"]), (False, "Key 已吊销"))

    def test_check_usable_sets_health_and_new_key_clears_it(self):
        row = record(models=["glm-x"])
        call = Call(row, lambda *a: answer(model="glm-x"), RefreshGuard(None, 30))
        call.timeline = True
        check(row, call, ["usable"], None, lambda _: True)
        self.assertEqual((row["health"]["state"], row["usable"]["models"][0]["name"]), ("ok", "glm-x"))
        state = dict(items={row["id"]: row}, settings={})
        changed = edit(state, dict(api_key="sk-" + secrets.token_hex(16)), row)
        self.assertNotIn("usable", changed)


class Service(unittest.TestCase):
    def setUp(self):
        f = test_v7.Directory()
        self.addCleanup(f.doCleanups)
        f.setUp()
        self.api, self.auth, self.store = f.api, f.auth, f.store
        with f.store.locked() as fd:
            vid, state = f.store.load(fd)
            row = next(r for r in state["items"].values() if "good.example" in r["base_url"])
            row.update(source="v5", models=["gpt-4o-mini"], usable=None)
            row.pop("usable")
            f.store.save(fd, vid, state)
        self.ident = row["id"]
        self.sent = []

        def send(row, path, payload, guard):
            self.sent.append((path, payload))
            return answer("7", "gpt-4o-mini") if payload else (404, {})
        self.api.send = send

    def post(self, op, **body):
        return self.api.call("POST", "/v2/items/%s/%s" % (self.ident, op), self.auth, body)

    def test_retest_from_the_phone_and_manual_speed_test(self):
        for _ in range(2):  # no once-a-day limit on an explicit retest
            item = self.post("check", what=["usable"])["item"]
        self.assertEqual((item["usable"]["ok"], item["usable"]["models"][0]["name"]), (True, "gpt-4o-mini"))
        out = self.post("test", model="gpt-4o-mini", prompt="Reply only with the integer: (17*9-13)/20.",
                        max_tokens=512)
        self.assertTrue(out["ok"])
        self.assertNotIn("cause", out)
        view = self.api.call("GET", "/v2/overview", self.auth, {})
        self.assertEqual(view["server"]["build"], 26)

    def test_command_line_probe(self):
        out = io.StringIO()
        with redirect_stdout(out):
            production.probe_usable(self.store, service=self.api)
        self.assertIn("能用：gpt-4o-mini", out.getvalue())
        self.assertNotIn("sk-", out.getvalue())


if __name__ == "__main__":
    unittest.main()
