"""V39: every row of the shared verdict table, on the Mac side, and the rules around it."""
import json
import unittest
from pathlib import Path

import make_verdicts
import usable
from test_v38 import Base, listed

TABLE = json.loads(Path(__file__).with_name("verdicts.json").read_text())


def document(body):
    """What the transport hands on: a JSON object, or nothing for a page."""
    return body if isinstance(body, dict) else {}


class Table(unittest.TestCase):
    def test_the_file_is_the_one_the_script_writes(self):
        self.assertEqual(Path(__file__).with_name("verdicts.json").read_text(), make_verdicts.TEXT)

    def test_call_boundaries_and_reasons(self):
        covered = set()
        for r in TABLE:
            body = document(r["body"])
            if "why" in r:
                self.assertEqual(usable.read_verdict(r["status"], body)[1], r["why"], r["name"])
            if "call" in r:
                found = usable.codes(body)
                covered.update(found)
                got = usable.classify(r["status"], " ".join(usable.evidence(body)[0]), found=found, document=body)
                self.assertEqual(got, r["call"], r["name"])
                self.assertIn(got, usable.CAUSES)
                self.assertIn(got, usable.ORDER)
        self.assertFalse(set(usable.CODES) - covered)

    def test_call_fields_not_duplicated_or_truncated(self):
        from test_usable import ask, record
        for row in TABLE:
            if row["name"].startswith(("review42-mixed", "review42-pair", "review43-")) and "call" in row:
                self.assertEqual(ask(record(), (403, row["body"]))["cause"], row["call"], row["name"])
        for stream, expected in [
            ({"code":"invalid_api_key"}, "key_invalid"),
            ({"message":"API key has been revoked."}, "revoked"),
            ({"message":"Token invalid: write access required, token is read-only"}, "scope_permission")
        ]:
            reply = {"stream_error": json.dumps(stream)}
            self.assertEqual(ask(record(), (200,reply))["cause"], expected)

    def test_every_row(self):
        wrong = [(r["name"], r["status"], r["expect"], got) for r in TABLE
                 for got in [usable.read_verdict(r["status"], document(r["body"]), "network" if not r["status"] else "")[0]]
                 if got != r["expect"]]
        self.assertEqual(len(TABLE), len({json.dumps([x["status"],x["body"]],sort_keys=True) for x in TABLE}))
        self.assertTrue(all(r["reason"] for r in TABLE))
        self.assertEqual(wrong[:12], [], "%d rows disagree" % len(wrong))


class Effects(Base):
    """The same rows through a whole pass, on a key that was green a moment ago."""
    test_the_file_is_the_one_the_script_writes = None

    def test_each_verdict_does_what_it_says(self):
        for r in TABLE:
            self.prepare()
            self.read(200, listed("gpt-5", "glm-5"))
            before = self.row()
            row = self.read(r["status"], r["body"] if isinstance(r["body"], dict) else {})
            name = "%s %s" % (r["name"], r["status"])
            if r["expect"] in ("dead", "paused"):
                self.assertEqual((row["alive"]["ok"], row["health"]["state"]), (False, "error"), name)
            elif r["expect"] == "arrears":
                self.assertEqual((row["alive"]["cause"], row["health"]["state"]), ("arrears", "ok"), name)
            elif r["expect"] in ("unconfirmed", "empty", "limited"):
                self.assertEqual(row["alive"], before["alive"], name)
                self.assertNotEqual(row["health"]["state"], "error", name)
                self.assertNotIn(row["last_try"]["result"], ("ok", "refused"), name)
            if r.get("why","").startswith("scope_"):
                self.assertEqual(row["last_try"]["result"], r["why"], name)
                restored = self.read(200, listed("gpt-5"))
                self.assertTrue(restored["alive"]["ok"], name)
                self.assertEqual(restored["last_try"]["result"], "ok", name)
            if r["expect"] == "ok":
                self.assertTrue(row["alive"]["ok"], name)
                self.assertIn("gpt-5", [m["name"] for m in row["usable"]["models"] + row["usable"]["history"]], name)
            else:
                self.assertEqual(row["usable"], before["usable"], name + " wrote over what requests showed")


class Public(Base):
    def test_a_public_list_confirms_no_key(self):
        def send(row, path, payload, guard):
            self.site.sent.append(path)
            if path.endswith("/key"):
                return 401, {"error": {"message": "Invalid API Key"}}
            return 200, listed("openai/gpt-5")
        self.prepare("https://openrouter.ai/api/v1")
        self.api.send = send
        self.age(1900)
        self.api.refresh_due()
        row = self.row()
        self.assertEqual((row["alive"]["ok"], row["health"]["state"]), (False, "error"), "the account was asked")

    def test_a_public_list_alone_is_not_a_confirmation(self):
        def send(row, path, payload, guard):
            return (503, {}) if path.endswith(("/key", "/credits")) else (200, listed("openai/gpt-5"))
        self.prepare("https://openrouter.ai/api/v1")
        self.api.send = send
        self.age(1900)
        self.api.refresh_due()
        row = self.row()
        self.assertNotIn("alive", row)
        self.assertEqual(row["models"], ["openai/gpt-5"], "the catalogue is still brought up to date")
        self.assertEqual(row["last_try"]["result"], "temporary")

    def test_one_round_reads_a_vendors_list_once(self):
        def send(row, path, payload, guard):
            self.site.sent.append(path)
            if path.endswith("/balance"):
                return 200, {"balance_infos": [{"currency": "CNY", "total_balance": "8"}]}
            return 200, listed("deepseek-v4")
        self.prepare("https://api.deepseek.com/v1")
        self.api.send = send
        self.site.sent.clear()
        self.api.refresh_due()
        self.assertEqual(sum(p.endswith("/models") for p in self.site.sent), 1, self.site.sent)


for name in [n for n in vars(Base) if n.startswith("test_")]:
    for case in (Effects, Public):
        setattr(case, name, None)

if __name__ == "__main__":
    unittest.main()
