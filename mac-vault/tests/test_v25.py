"""Official vendors are never speed tested; relays still are. Fake wires, disposable vault."""
import io
import re
import unittest
from contextlib import redirect_stdout
from pathlib import Path

import production
import test_v7
import usable
from test_usable import answer, record
from v5_checks import Call, check, query
from vault_upstream import RefreshGuard

ROOT = Path(__file__).resolve().parents[2]


def run(row, listing, sent):
    def send(row, path, payload, guard):
        sent.append((path, payload))
        return listing if payload is None else answer()
    call = Call(row, send, RefreshGuard(None, 40))
    call.timeline = True
    check(row, call, ["usable"], None, lambda _: True)
    return row


class Official(unittest.TestCase):
    def test_only_the_free_list_is_read(self):
        for host in ("api.deepseek.com", "api.openai.com", "dashscope.aliyuncs.com", "open.bigmodel.cn"):
            sent = []
            row = run(record(host), (200, {"data": [{"id": "m-1"}]}), sent)
            self.assertEqual([(p.endswith("/models"), body) for p, body in sent], [(True, None)], host)
            self.assertEqual((row["usable"]["ok"], row["usable"]["models"], row["usable"]["sent"]), (True, [], 0))

    def test_a_refused_key_is_recorded_and_cleared_again(self):
        row = run(record("api.openai.com"), (401, {"error": {"code": "invalid_api_key"}}), [])
        self.assertEqual((row["usable"]["ok"], row["usable"]["cause"], row["health"]["state"]),
                         (False, "key_invalid", "error"))
        run(row, (200, {"data": [{"id": "gpt-x"}]}), [])
        self.assertEqual((row["usable"]["ok"], row["health"]["state"]), (True, "ok"))

    def test_outage_keeps_what_was_known_and_a_list_does_not_prove_money(self):
        row = run(record("api.anthropic.com", provider="anthropic"), (200, {"data": [{"id": "claude-x"}]}), [])
        row["usable"] = usable.record([], [("claude-x", "arrears")])
        run(row, (200, {"data": [{"id": "claude-x"}]}), [])
        self.assertEqual(row["usable"]["cause"], "arrears")
        run(row, (503, {}), [])
        self.assertEqual(row["usable"]["cause"], "arrears")

    def test_a_public_list_does_not_clear_a_refusal(self):
        row = record("openrouter.ai")
        row["usable"] = usable.record([], [("m", "key_invalid")])
        run(row, (200, {"data": [{"id": "a/b"}]}), [])
        self.assertEqual(row["usable"]["cause"], "key_invalid")

    def test_vendor_without_balance_is_labelled_not_probed(self):
        row, asked = record("api.openai.com"), []
        q = query(row, Call(row, lambda *a: asked.append(a) or (404, {}), RefreshGuard(None, 5)))
        self.assertEqual((q["display"], q["cause"], asked), ("官方不提供余额", "not_provided", []))

    def test_relays_are_still_asked(self):
        sent = []
        row = run(record("relay.example", models=["gpt-4o-mini"]), (200, {"data": [{"id": "gpt-4o-mini"}]}), sent)
        self.assertEqual(sum(body is not None for _, body in sent), 1)
        self.assertEqual(row["usable"]["models"][0]["name"], "gpt-4o-mini")

    def test_same_domain_list_as_the_app(self):
        swift = (ROOT / "ios-vault/Vault/Core/Logic.swift").read_text()
        block = swift[swift.index("enum Station {"):]
        block = block[:block.index("\n    ]")]
        self.assertEqual({d for d, _ in re.findall(r'\("([a-z0-9.-]+)", "([^"]+)"\)', block)}, set(usable.DIRECT_SITES))


class CommandLine(unittest.TestCase):
    def test_probe_usable_pays_only_for_relays(self):
        f = test_v7.Directory()
        self.addCleanup(f.doCleanups)
        f.setUp()
        with f.store.locked() as fd:
            vid, state = f.store.load(fd)
            rows = [r for r in state["items"].values() if r["kind"] == "api_key" and r["base_url"]][:2]
            for other in state["items"].values():
                other["source"] = "x"
            for row, url in zip(rows, ("https://api.deepseek.com/v1", "https://relay.example/v1")):
                row.update(source="v5", base_url=url, provider="other", models=["m-1"])
                row.pop("usable", None)
            f.store.save(fd, vid, state)
        asked = []

        def send(row, path, payload, guard):
            if payload is None:
                return 200, {"data": [{"id": "m-1"}]}
            asked.append(row["base_url"])
            return answer(model="m-1")
        f.api.send = send
        out = io.StringIO()
        with redirect_stdout(out):
            production.probe_usable(f.store, service=f.api)
        self.assertEqual(asked, ["https://relay.example/v1"])
        self.assertIn("官方：只验钥匙，可用", out.getvalue())


if __name__ == "__main__":
    unittest.main()
