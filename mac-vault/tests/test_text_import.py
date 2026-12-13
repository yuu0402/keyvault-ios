"""Pasted-text import with synthetic keys, a disposable vault and no network."""
import io
import json
import os
import secrets
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch

import production
import test_v7
import text_import
from vault_data import VaultError


def key(prefix="sk-", n=24):
    return prefix + secrets.token_hex(n)


def rows(text):
    return text_import.parse(text)


def pairs(text):
    return {x["key"]: (x["url"], x["name"]) for x in rows(text) if x["key"]}


class Formats(unittest.TestCase):
    def test_one_per_line_with_chinese(self):
        a, b = key(), key()
        got = pairs("帮我存一下\n月亮站 https://moon.example/v1 %s\n星星中转 地址：star.example.com key：%s 余额还有10刀\n" % (a, b))
        self.assertEqual(got[a], ("https://moon.example/v1", "月亮站"))
        self.assertEqual(got[b][0], "https://star.example.com")

    def test_header_then_keys(self):
        a, b = key(), key()
        got = pairs("名称：太阳站\n接口地址：https://sun.example\n主力 %s\n备用：%s\n" % (a, b))
        self.assertEqual({v[0] for v in got.values()}, {"https://sun.example"})
        self.assertEqual(got[a][1], "太阳站")

    def test_blank_line_and_key_first(self):
        a, b = key(), key()
        self.assertEqual(pairs("云站\nhttps://cloud.example\n\n%s\n" % a)[a], ("https://cloud.example", "云站"))
        self.assertEqual(pairs("密钥: %s\n地址: https://after.example/v1/chat/completions\n" % b)[b][0],
                         "https://after.example/v1")

    def test_env_both_protocols(self):
        a, b = key("fm_"), key()
        got = rows("export ANTHROPIC_BASE_URL=https://a.example\nexport ANTHROPIC_AUTH_TOKEN=%s\n"
                   "export OPENAI_BASE_URL=\"https://b.example/v1\"\nexport OPENAI_API_KEY=\"%s\"\n" % (a, b))
        self.assertEqual([(x["key"], x["url"]) for x in got],
                         [(a, "https://a.example"), (b, "https://b.example/v1")])
        self.assertEqual(got[0]["provider"], "anthropic")

    def test_json_and_cc_switch_export(self):
        a, b, c = key(), key("fm_"), key()
        export = {"providers": [
            {"name": "导出甲", "websiteUrl": "https://home.example",
             "settingsConfig": {"env": {"ANTHROPIC_BASE_URL": "https://api.jia.example", "ANTHROPIC_AUTH_TOKEN": b}}},
            {"name": "导出乙", "settingsConfig": {"auth": {"OPENAI_API_KEY": c},
                                              "config": 'model="x"\nbase_url = "https://yi.example/v1"\n'}}]}
        text = "这是配置：\n```json\n%s\n```\n还有 {\"名称\":\"丙站\",\"baseUrl\":\"https://bing.example\",\"apiKey\":\"%s\"}" % (
            json.dumps(export, ensure_ascii=False, indent=2), a)
        got = pairs(text)
        self.assertEqual(got[a], ("https://bing.example", "丙站"))
        self.assertEqual(got[b], ("https://api.jia.example", "导出甲"))
        self.assertEqual(got[c], ("https://yi.example/v1", "导出乙"))

    def test_official_formats_and_missing_address(self):
        ant, oai, router, plain = key("-".join(("sk", "ant", "api03", ""))), key("sk-proj-"), key("sk-or-v1-"), key()
        got = rows("\n\n".join((ant, oai, router, plain)))
        self.assertEqual([x["url"] for x in got], ["https://api.anthropic.com", "https://api.openai.com/v1",
                                                   "https://openrouter.ai/api/v1", ""])
        self.assertTrue(got[3]["reason"].startswith("缺地址"))

    def test_never_lends_an_address(self):
        a, b, c, d = key(), key(), key(), key()
        self.assertEqual(pairs("甲站 https://jia.example %s\n乙站 %s\n" % (a, b))[b][0], "")
        got = pairs("甲站\nhttps://jia.example\n%s\n乙站\n%s\n" % (c, d))
        self.assertEqual((got[c][0], got[d][0]), ("https://jia.example", ""))
        got = pairs("https://one.example\nhttps://two.example\n%s\n" % a)
        self.assertEqual(got[a][0], "")
        self.assertEqual(pairs("https://relay.example\n%s\n%s\n" % (a, key("sk-proj-")))[a][0],
                         "https://relay.example")
        official = key("sk-proj-")
        self.assertEqual(pairs("https://relay.example\n%s\n%s\n" % (a, official))[official][0],
                         "https://api.openai.com/v1")

    def test_official_key_is_not_sent_to_a_nearby_link(self):
        official = key("-".join(("sk", "ant", "api03", "")))
        got = pairs("教程看 https://blog.example\n%s\n" % official)
        self.assertEqual(got[official][0], "https://api.anthropic.com")

    def test_unsupported_addresses_are_not_guessed(self):
        a, b = key(), key()
        got = rows("http://192.0.2.41:3000 %s\n\nhttps://x.example/strange/path %s\n" % (a, b))
        self.assertEqual([x["url"] for x in got], ["", ""])

    def test_non_model_and_logins_are_skipped(self):
        secret = [key(), key("example-"), key("-".join(("sk", "ant", "oat01", ""))), key("ghp_"), "A1b2" * 10]
        pem = "-----BEGIN %s-----\n%s\n-----END %s-----" % ("OPENSSH PRIVATE KEY", "b3Blbn" * 12, "OPENSSH PRIVATE KEY")
        got = rows("服务器登录 192.0.2.11\n密码：%s\nkey %s\n\nSSH https://excluded.example\nkey: %s\n\n%s\n\n%s\n\n%s\n\n"
                   "服务器登录 https://server.example 账号 admin 密码 %s\n\n192.0.2.1:22\n192.0.2.2:22\n" % (
                       secret[1], secret[0], secret[4], pem, secret[2], secret[3], secret[1]))
        self.assertEqual([x["key"] for x in got if x["key"]], [])
        self.assertTrue(all(x["result"] == "跳过" for x in got))
        shown = json.dumps(got, ensure_ascii=False)
        for value in (secret[0], secret[1], secret[3], "b3Blbn"):
            self.assertNotIn(value, shown)

    def test_noise_is_not_a_key(self):
        a = key()
        got = rows("好用的站 https://noise.example\n模型 claude-sonnet-4-5-20250929 和 gemini-2.5-flash-preview-09-2025\n"
                   "订单号 2025120912345678\n%s\n截断的 %s...%s\n" % (a, a[:11], a[-4:]))
        self.assertEqual([x["key"] for x in got if x["key"]], [a])
        self.assertIn("密钥不完整", [x["reason"] for x in got])

    def test_messy_layouts(self):
        a, b, c, d = key(), key(), key(), key()
        got = pairs("这是新买的：%s\n\n1. **月亮中转**\n   - 地址: `https://api.moon.example/v1`\n   - Key: `%s`\n\n"
                    "名称 | 地址 | key\n海角 | coast.example.com/v1 | %s\n\n中转A https://a.example/register?aff=1 注册后用\n"
                    "api: https://api.b.example\n%s\n" % (a, b, c, d))
        self.assertEqual(got[a], ("", "缺地址的钥匙"))
        self.assertEqual(got[b], ("https://api.moon.example/v1", "月亮中转"))
        self.assertEqual(got[c], ("https://coast.example.com/v1", "海角"))
        self.assertEqual(got[d][0], "https://api.b.example")

    def test_hosts_and_hunting_platform_blocks_are_not_model_keys(self):
        got = rows("IP 192.0.2.41 端口22 用户 root 密码 %s\n\n"
                   "SSH 账号 example key %s\n\n192.0.2.42 密码 %s\n" % (key(""), key(""), key("Zz9")))
        self.assertEqual([x["result"] for x in got], ["跳过"] * len(got))

    def test_name_never_carries_a_secret(self):
        a = key()
        password = "sample" + secrets.token_hex(7)
        got = rows("密码 %s\n%s https://n.example %s\n" % (password, password, a))
        self.assertNotIn(password[:7], " ".join(x["name"] for x in got))


class Importing(unittest.TestCase):
    def setUp(self):
        f = test_v7.Directory()
        self.addCleanup(f.doCleanups)
        f.setUp()
        self.f, self.store = f, f.store
        self.vault = f.store.path / "vault.bin"
        self.a, self.b, self.lost = key(), key(), key()
        self.text = ("甲站 https://jia.example %s\n\n乙站 https://yi.example/v1 %s\n\n%s\n\n甲站 https://jia.example/v1 %s\n"
                     % (self.a, self.b, self.lost, self.a))

    def mine(self):
        return {r["key"]: r for r in self.f.state()["items"].values()
                if r.get("key") in (self.a, self.b, self.lost)}

    def backups(self):
        return list(self.store.path.parent.glob("ExampleVault-before-import-*/vault.bin"))

    def test_dedup_backup_and_report(self):
        before, old = self.vault.read_bytes(), self.f.state()
        _, report = text_import.run(self.store, self.text)
        state = self.f.state()
        self.assertEqual(len(state["items"]), len(old["items"]) + 3)
        self.assertEqual([x["result"] for x in report["lines"]], ["新增", "新增", "新增", "已存在"])
        self.assertEqual(self.mine()[self.lost]["base_url"], "")
        self.assertEqual(self.mine()[self.a]["tags"], ["AI 收件"])
        saved, = self.backups()
        self.assertEqual((saved.read_bytes(), str(saved)), (before, report["backup"]))
        shown = text_import.text(report, [], self.vault)
        for value in (self.a, self.b, self.lost):
            self.assertNotIn(value, shown)
        self.assertIn("…" + self.a[-4:], shown)
        after = self.vault.read_bytes()
        self.assertEqual(text_import.run(self.store, self.text)[1]["backup"], "")
        self.assertEqual(self.vault.read_bytes(), after)

    def test_later_address_fills_the_same_row(self):
        text_import.run(self.store, self.lost)
        ident = self.mine()[self.lost]["id"]
        _, report = text_import.run(self.store, "补一下 https://found.example %s" % self.lost)
        row = self.mine()[self.lost]
        self.assertEqual((row["id"], row["base_url"]), (ident, "https://found.example"))
        self.assertTrue(report["lines"][0]["fresh"])
        _, again = text_import.run(self.store, self.lost)
        self.assertEqual(again["lines"][0]["result"], "已存在")
        self.assertEqual(len([1 for r in self.f.state()["items"].values() if r.get("key") == self.lost]), 1)

    def test_failed_write_restores_the_vault(self):
        before = self.vault.read_bytes()
        save = self.store.save

        def broken(*args):
            save(*args)
            raise VaultError("boom")
        with patch.object(self.store, "save", side_effect=broken), self.assertRaises(VaultError) as caught:
            text_import.run(self.store, self.text)
        self.assertEqual(self.vault.read_bytes(), before)
        self.assertIn(str(self.backups()[0]), str(caught.exception))
        with patch("vault_write.tempfile.mkdtemp", side_effect=OSError), self.assertRaises(OSError):
            text_import.run(self.store, self.text)
        self.assertEqual(self.vault.read_bytes(), before)

    def test_command_checks_new_rows_only_and_deletes_the_source(self):
        service = self.f.api
        calls = []

        def send(row, path, payload, guard):
            calls.append((row["key"], path, payload))
            if path.endswith("/models"):
                return 200, {"data": [{"id": "gpt-4o-mini"}]}
            if payload:
                return 200, {"model": "gpt-4o-mini", "usage": {"prompt_tokens": 12, "completion_tokens": 1},
                             "choices": [{"message": {"content": "7"}, "finish_reason": "stop"}]}
            return 404, {}
        service.send = send
        source = Path(self.store.path.parent) / "inbox.txt"
        source.write_text(self.text)
        out = io.StringIO()
        with patch.object(production, "online_service", return_value=service), redirect_stdout(out):
            self.assertEqual(production.import_text(self.store, str(source), False, False, True), 0)
        self.assertFalse(source.exists())
        self.assertEqual({c[0] for c in calls}, {self.a, self.b})
        self.assertEqual(sum(bool(c[2]) for c in calls), 2)  # asked for with --test: one model each
        self.assertIn("共发了 2 次付费请求", out.getvalue())
        self.assertEqual(self.mine()[self.a]["models"], ["gpt-4o-mini"])
        self.assertFalse(self.mine()[self.a].get("fingerprints"))
        shown = out.getvalue()
        self.assertIn("模型 1 个", shown)
        for value in (self.a, self.b, self.lost):
            self.assertNotIn(value, shown)

    def test_default_import_sends_nothing_that_costs_money(self):
        service = self.f.api
        calls = []

        def send(row, path, payload, guard):
            calls.append(payload)
            return (200, {"data": [{"id": "gpt-4o-mini"}]}) if path.endswith("/models") else (404, {})
        service.send = send
        source = Path(self.store.path.parent) / "inbox.txt"
        source.write_text(self.text)
        out = io.StringIO()
        with patch.object(production, "online_service", return_value=service), redirect_stdout(out):
            self.assertEqual(production.import_text(self.store, str(source), False, False), 0)
        self.assertEqual([p for p in calls if p is not None], [])
        self.assertIn("还没测过", out.getvalue())
        self.assertIn("共发了 0 次付费请求", out.getvalue())
        self.assertIs(service.send, send)

    def test_keep_and_unrecognised_and_stdin(self):
        source = Path(self.store.path.parent) / "inbox.txt"
        source.write_text(self.text)
        with redirect_stdout(io.StringIO()):
            production.import_text(self.store, str(source), True, True)
            self.assertTrue(source.exists())
            source.write_text("今天天气不错")
            production.import_text(self.store, str(source), False, True)
            self.assertTrue(source.exists())
            with patch("sys.stdin", Mock(buffer=io.BytesIO(self.text.encode("gb18030")))):
                self.assertEqual(production.import_text(self.store, "-", False, True), 0)
        link = source.with_name("link.txt")
        os.symlink(source, link)
        with self.assertRaises(OSError):
            text_import.read_source(str(link))


if __name__ == "__main__":
    unittest.main()
