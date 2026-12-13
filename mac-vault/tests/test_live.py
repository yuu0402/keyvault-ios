"""Regression for production source, single-run authorization, TLS and probe rules."""
import secrets
from contextlib import nullcontext
from copy import deepcopy
from pathlib import Path
import subprocess
import tempfile
import unittest

from live_ops import add_rows, attempt, classifier, configure_outgoing, reserve_check
from live_sources import active_codex_url, provider_item, provider_rows
from tls_identity import check_leaf
from vault_data import PublicFields, VaultError, public
from vault_upstream import checked_addresses, proxy_dns_guard
import socket

K = secrets.token_hex(16)

class Memory:
    def __init__(self):
        self.rows = {"items":{}}
    def locked(self):
        return nullcontext(None)
    def load(self, fd):
        return b"mock", deepcopy(self.rows)
    def save(self, fd, vault_id, state, before_replace=lambda: None):
        before_replace()
        self.rows = deepcopy(state)

def entry(host=None):
    env = {"ANTHROPIC_API_KEY": K}
    if host:
        env["ANTHROPIC_BASE_URL"] = host
    return provider_item("Fixture", "claude", {"env": env})

class Live(unittest.TestCase):
    def test_ignored_auth_session(self):
        for env in ({"ANTHROPIC_AUTH_TOKEN": K}, {"ANTHROPIC_API_KEY":"oauth-" + secrets.token_hex(16)}):
            with self.assertRaises(VaultError):
                provider_item("Fixture", "claude", {"env": env})
        a = active_codex_url('model_provider = "first"\n[model_providers.first]\nbase_url="https://chosen.example"\n[model_providers.second]\nbase_url="https://ignored.example"')
        self.assertEqual(a, "https://chosen.example")
        self.assertIsNone(active_codex_url('model_provider = "first"\nbase_url="https://ambiguous.example"'))

    def test_transient_permission_and_same_key_budget(self):
        store = Memory()
        a, b = entry("https://relay-one.example"), entry("https://relay.example")
        self.assertEqual(add_rows(store, [a,b,a]), {"api_key":2, "duplicate":1})
        first, second = [configure_outgoing(store, True, row["id"])[0] for row in (a,b)]
        calls = []
        def wire(root, adapter, operation, key, guard, target=None):
            calls.append(operation)
            if operation == "models":
                return {"data":[{"id":"claude-fixture-haiku"}]}
            return {"model":target,"stop_reason":"end_turn","usage":{"input_tokens":4,"output_tokens":1},
                    "content":[{"type":"text","text":"7"}]}
        result = attempt(store, first, True, wire)
        result2 = attempt(store, second, True, wire)
        self.assertEqual((result["probe"], result["probe_reserved"], result2["probe"]), ("符合",1,"今日已用"))
        self.assertEqual(calls.count("probe"), 1)
        self.assertTrue(all(row["egress"] is None for row in store.rows["items"].values()))
        p = public(store.rows["items"][a["id"]],PublicFields(store.rows["items"].values()))
        self.assertEqual(p["probe"]["state"], "符合")
        self.assertNotIn(K, str(p))

    def test_api_only_unbound_and_daily_reservation(self):
        pending, = provider_rows("Record", "codex", {"auth":{"OPENAI_API_KEY":K},
                                                   "config":"model_provider = \"ambiguous\""})
        self.assertEqual(pending["base_url"], "")
        self.assertEqual(provider_rows("No", "claude", {"env":{"ANTHROPIC_AUTH_TOKEN":K}}), [])
        relay, = provider_rows("Yes", "claude", {"env":{"ANTHROPIC_AUTH_TOKEN":K,
                                                       "ANTHROPIC_BASE_URL":"https://relay.example"}})
        self.assertEqual(relay["auth_style"],"relay-bearer")
        store=Memory()
        self.assertEqual(add_rows(store,[pending,relay])["api_key"],1)
        route, = configure_outgoing(store, True)
        self.assertTrue(reserve_check(store,route,"2026-12-12"))
        self.assertFalse(reserve_check(store,route,"2026-12-12"))
        self.assertTrue(reserve_check(store,route,"2026-12-13"))

    def test_fake_ip_only_for_connect_other_unsafe_answers_die(self):
        def dns(*ips):
            return lambda *_: [(socket.AF_INET,socket.SOCK_STREAM,socket.IPPROTO_TCP,"",(ip,443)) for ip in ips]
        self.assertIsNone(proxy_dns_guard("api.example", dns("198.18.1.43")))
        with self.assertRaises(ValueError):
            checked_addresses("api.example",dns("198.18.1.43"))
        for ips in (("127.0.0.1",), ("198.18.1.2","127.0.0.2"), ("192.0.2.45",)):
            with self.assertRaises(ValueError):
                proxy_dns_guard("api.example",dns(*ips))
    def test_classifier_unknown_and_inconsistent(self):
        self.assertEqual(classifier({}, "anthropic", "m", 1, bool)["state"], "证据不足")
        value = {"model":"m","stop_reason":"end_turn","usage":{"input_tokens":5,"output_tokens":1},
                 "content":[{"type":"text","text":"8"}]}
        self.assertEqual(classifier(value,"anthropic","m",2,bool)["state"],"可疑")

    def test_exact_single_certificate_ip(self):
        with tempfile.TemporaryDirectory() as t:
            for san, accepted in (("IP:192.0.2.21", True), ("IP:192.0.2.22", False),
                                  ("IP:192.0.2.21,DNS:extra.example",False)):
                key, cert = Path(t)/"key", Path(t)/"cert"
                subprocess.run(("/usr/bin/openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","1",
                               "-subj","/CN=fixture","-addext","subjectAltName="+san,
                               "-keyout",str(key),"-out",str(cert)),capture_output=True,check=True)
                if accepted:
                    self.assertEqual(len(check_leaf(cert, "192.0.2.21")), 64)
                else:
                    with self.assertRaises(ValueError):
                        check_leaf(cert,"192.0.2.21")

if __name__ == "__main__":
    unittest.main()
