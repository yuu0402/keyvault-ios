"""Relay balance readings and reasons, against fake panels. No network."""
import secrets
from contextlib import nullcontext
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import MagicMock, patch

import production
from v5_checks import BILL, DASH, DASH_USAGE, HTTPS, PATHS, SELF, SUB, TOKEN, USAGE, Call, check, query
from v5_state import edit, official, relay, upgrade
from vault import HttpError
from vault_upstream import RefreshGuard

STATUS, MODELS = PATHS["status"], "/v1/models"


def record(host="panel.example", **extra):
    state = dict(items={}, settings={})
    row = edit(state, dict(label="假站", provider="other", base_url="https://" + host + "/v1",
                           api_key="sk-" + secrets.token_hex(16), **extra))
    upgrade(dict(items={row["id"]: row}))
    return row


def status(kind="USD", per=500000, rate=7.2):
    return 200, {"success": True, "data": {"quota_per_unit": per, "quota_display_type": kind,
                                           "display_in_currency": True, "usd_exchange_rate": rate}}


def token(left, used, unlimited=False, total=None):
    return 200, {"code": True, "data": dict(object="token_usage", unlimited_quota=unlimited, total_available=left, total_used=used,
                                            total_granted=left + used if total is None else total, expires_at=0)}


class Panel:
    def __init__(self, table, row=None):
        self.table, self.paths = table, []
        self.row = row or record()

    def wire(self, row, path, payload, guard):
        assert payload is None
        self.paths.append(path)
        return self.table.get(path, (404, {}))

    def call(self):
        return Call(self.row, self.wire, RefreshGuard(None, 5))

    def ask(self):
        return query(self.row, self.call())


class Money(unittest.TestCase):
    def test_token_quota_becomes_money(self):
        for kind, rate, unit, shown in (("USD", 7.2, "USD", "剩 $10.00 / 共 $12.00"),
                                        ("CNY", 1, "CNY", "剩 ¥10.00 / 共 ¥12.00")):
            q = Panel({TOKEN: token(5_000_000, 1_000_000), STATUS: status(kind, rate=rate)}).ask()
            self.assertEqual((q["unit"], q["remaining"], q["used"], q["display"]), (unit, 10, 2, shown))

    def test_raw_quota_kept_when_the_site_does_not_price_it(self):
        for answer in ((404, {}), status("TOKENS"), (200, {"data": {"quota_per_unit": 0}})):
            q = Panel({TOKEN: token(5_000_000, 0), STATUS: answer}).ask()
            self.assertEqual((q["unit"], q["remaining"]), ("站点额度", 5_000_000))

    def test_uncapped_key_shows_the_account_wallet(self):
        panel = Panel({TOKEN: token(-500, 500, True, 0), STATUS: status("CNY", rate=1),
                       BILL: (200, {"object": "billing_subscription", "hard_limit_usd": 6802}), USAGE: (200, {"total_usage": 515295})})
        q = panel.ask()
        self.assertEqual((q["unit"], q["remaining"], q["total"], q["kind"]), ("CNY", 1649.05, 6802, "balance"))
        self.assertFalse(q["unlimited"])
        self.assertIn("账户余额", q["reason"])

    def test_uncapped_key_without_a_wallet_shows_what_it_spent(self):
        q = Panel({TOKEN: token(-500000, 500000, True, 0), STATUS: status(),
                   BILL: (200, {"object": "billing_subscription", "hard_limit_usd": 100000000}), USAGE: (200, {"total_usage": 100})}).ask()
        self.assertTrue(q["unlimited"])
        self.assertEqual((q["display"], q["used"]), ("不限额 · 已用 $1.00", 1))
        self.assertIn("登录", q["reason"])

    def test_billing_amounts_are_already_money(self):
        q = Panel({BILL: (200, {"object": "billing_subscription", "hard_limit_usd": 25}), USAGE: (200, {"total_usage": 100}),
                   STATUS: status("CNY", rate=1)}).ask()
        self.assertEqual((q["unit"], q["remaining"]), ("CNY", 24))

    def test_tiny_amounts_stay_readable(self):
        q = Panel({TOKEN: token(-26, 26, True, 0), STATUS: status("CNY", rate=1)}).ask()
        self.assertEqual(q["display"], "不限额 · 已用 不到 ¥0.01")

    def test_debt_is_shown_as_debt(self):
        q = Panel({SUB: (200, {"mode": "unrestricted", "isValid": True, "balance": -0.0181, "remaining": -0.0181,
                               "unit": "USD"})}).ask()
        self.assertEqual((q["state"], q["remaining"], q["display"]), ("available", -0.0181, "欠费 $0.02"))

    def test_units_are_cached_and_a_throttled_status_keeps_the_balance(self):
        panel = Panel({TOKEN: token(500000, 0), STATUS: status()})
        panel.ask()
        panel.ask()
        self.assertEqual(panel.paths.count(STATUS), 1)
        busy = Panel({TOKEN: token(500000, 0), STATUS: (429, {})})
        call = busy.call()
        self.assertEqual(query(busy.row, call)["state"], "available")
        self.assertFalse(call.limited)


class Reasons(unittest.TestCase):
    def why(self, table):
        q = Panel(table).ask()
        self.assertNotIn("不支持查询", q["display"])
        return q.get("cause"), q["display"]

    def test_dead_keys(self):
        for code, body, cause in (
                (401, {"error": {"message": "API key has been revoked."}}, "key_invalid"),
                (403, {"code": "GROUP_NOT_ALLOWED", "message": "x"}, "group_revoked"),
                (403, {"code": "INSUFFICIENT_BALANCE"}, "arrears"),
                (401, {"code": "INVALID_API_KEY"}, "key_invalid")):
            self.assertEqual(self.why({MODELS: (code, body), SUB: (code, body)})[0], cause)
        self.assertEqual(self.why({MODELS: (401, {"error": {"message": "revoked"}})})[1], "这次没验证通过")

    def test_live_key_without_a_balance_api(self):
        ok = (200, {"data": [{"id": "gpt-x"}]})
        self.assertEqual(self.why({MODELS: ok}), ("not_provided", "本站不提供余额"))
        self.assertEqual(self.why({MODELS: ok, SELF: (401, {})}), ("needs_login", "需管理员令牌"))

    def test_outage_is_not_a_verdict(self):
        q = Panel({TOKEN: (503, {})}).ask()
        self.assertEqual((q["state"], q.get("cause")), ("unknown", None))

    def test_dead_key_marks_health_and_recovery_clears_it(self):
        said = (401, {"error": {"code": "invalid_api_key"}})
        panel = Panel({MODELS: said, SUB: said})
        call = panel.call()
        call.timeline = True
        check(panel.row, call, ["quota"], None, lambda _: True)
        self.assertEqual(panel.row["health"]["state"], "error")
        panel.table = {SUB: (200, {"balance": 3, "unit": "USD"})}
        call = panel.call()
        call.timeline = True
        check(panel.row, call, ["quota"], None, lambda _: True)
        self.assertEqual((panel.row["health"]["state"], panel.row["quota_v5"]["remaining"]), ("ok", 3))

    def test_one_endpoint_tick_keeps_the_full_diagnosis(self):
        panel = Panel({MODELS: (200, {"data": []})})
        panel.row["quota_v5"] = panel.ask()
        panel.paths.clear()
        call = panel.call()
        call.scheduled = True
        q = query(panel.row, call)
        self.assertEqual((q["cause"], len(panel.paths)), ("not_provided", 1))

    def test_vendors_are_not_treated_as_panels(self):
        for host in ("api.perplexity.ai", "discovery-api.intern-ai.org.cn", "api.openai.com"):
            panel = Panel({}, record(host))
            self.assertFalse(relay(panel.row))
            self.assertEqual((panel.ask()["display"], panel.paths), ("官方不提供余额", []))


class Boundary(unittest.TestCase):
    def test_status_carries_no_key_and_refusals_are_read_bounded(self):
        row = record()
        connection = MagicMock()
        answer = connection.getresponse.return_value.__enter__.return_value
        answer.status = 401
        answer.getheader.side_effect = lambda name, default=None: default
        answer.read.return_value = b'{"code":"INVALID_API_KEY"}'
        with patch("v5_checks.proxy_dns_guard"), patch("v5_checks.DiodosHTTPS", return_value=connection):
            wire = HTTPS(lambda: 1234)
            self.assertEqual(wire(row, STATUS, None, RefreshGuard(lambda _: nullcontext(), 5)),
                             (401, {"code": "INVALID_API_KEY"}))
            headers = connection.request.call_args.kwargs["headers"]
            self.assertNotIn("Authorization", headers)
            self.assertNotIn(row["key"], str(connection.request.call_args))
            answer.read.assert_called_once_with(65536)

    def test_no_link_to_cc_switch(self):
        self.assertFalse(production.Detached().status({})["available"])
        with self.assertRaises(HttpError) as caught:
            production.Detached().operate({}, b"", None)
        self.assertEqual(caught.exception.status, 409)
        with TemporaryDirectory() as folder:
            service = production.online_service(MagicMock(codec=None, path=Path(folder)))
        self.assertIsInstance(service.switch, production.Detached)
        root = Path(production.__file__).parent
        self.assertNotIn(".cc-switch", (root / "production.py").read_text())
        self.assertFalse((root / "cc_import.py").exists())


if __name__ == "__main__":
    unittest.main()
