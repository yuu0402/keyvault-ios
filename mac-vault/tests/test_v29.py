"""OpenRouter has two ceilings. Only the tighter one can be spent. Synthetic numbers and identities only."""
import unittest

from test_vault import record
from v5_checks import Call, query, check, PATHS, HTTPS
from v5_state import blank_quota
from vault_upstream import RefreshGuard


def site(key, credits, status=200):
    def wire(row, path, *_):
        if path == PATHS["router"]:
            return 200, dict(data=key)
        if path == PATHS["credits"]:
            return status, dict(data=credits) if status == 200 else {}
        return 404, {}
    row = record(base_url="https://openrouter.ai/api/v1")
    return row, Call(row, wire, RefreshGuard(None, 5))


def key(limit=None, left=None, used=1.0, owner="user_a", free=998):
    return dict(limit=limit, limit_remaining=left, usage=used, creator_user_id=owner,
                free_model_daily_requests=dict(used=1000 - free, limit=1000, remaining=free))


class Spendable(unittest.TestCase):
    def read(self, *args, **kw):
        row, call = site(*args, **kw)
        return query(row, call)

    def test_account_is_tighter_than_the_key_limit(self):
        q = self.read(key(100, 83.0, 17.0), dict(total_credits=25, total_usage=23.25))
        self.assertEqual((q["remaining"], q["limited_by"], q["unlimited"], q["kind"]), (1.75, "account", False, "spendable"))
        self.assertEqual([d["name"] for d in q["details"]], ["账户里剩的充值", "这把 Key 的上限还剩", "今天免费模型还能用"])
        self.assertEqual(q["display"], "剩 $1.75")

    def test_key_limit_is_tighter_than_the_account(self):
        q = self.read(key(10, 0.5), dict(total_credits=100, total_usage=1))
        self.assertEqual((q["remaining"], q["limited_by"]), (0.5, "key"))

    def test_an_uncapped_key_can_only_spend_the_account(self):
        q = self.read(key(), dict(total_credits=10, total_usage=9.966))
        self.assertEqual(q["remaining"], 0.034)
        self.assertEqual(q["limited_by"], "account")
        self.assertEqual(q["used"], 1.0)

    def test_same_account_has_the_same_name_and_no_identity_leaks(self):
        credit = dict(total_credits=10, total_usage=1)
        a, b, c = (self.read(key(owner=o), credit)["account"] for o in ("user_a", "user_a", "user_b"))
        self.assertEqual(a, b)
        self.assertNotEqual(a, c)
        self.assertNotIn("user", a)

    def test_no_account_figure_means_no_number_at_all(self):
        q = self.read(key(100, 83.0), {}, status=403)
        self.assertEqual((q["state"], q["remaining"], q["unlimited"]), ("unknown", None, False))
        self.assertEqual(q["display"], "余额没查到")

    def test_a_full_check_stores_the_spendable_figure(self):
        row, call = site(key(100, 83.0), dict(total_credits=25, total_usage=23.25))
        row.update(quota_v5=blank_quota(), health=dict(state="ok"))
        check(row, call, ["quota"], None, lambda _: True)
        self.assertEqual(row["quota_v5"]["remaining"], 1.75)
        self.assertEqual(row["quota_v5"]["history"][-1]["remaining"], 1.75)

    def test_only_the_aggregator_may_read_credits(self):
        row = record(base_url="https://api.deepseek.com")
        with self.assertRaises(ValueError):
            HTTPS(lambda: 1)(row, PATHS["credits"], None, RefreshGuard(None, 5))


if __name__ == "__main__":
    unittest.main()
