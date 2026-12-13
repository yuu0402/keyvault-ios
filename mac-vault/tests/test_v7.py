"""Offline provider directory and per-day refresh regression coverage."""
import io
import json
import sqlite3
import unittest
from contextlib import redirect_stdout
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock
from provider_directory import FIELD, address, catalog, checksum, clients, database, snapshot
from v5_api import OnlineService
from v5_dev import build
from vault import HttpError


class Directory(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        base, token, _ = build(self.root)
        self.api = OnlineService(base.store,None,Mock(wraps=base.send),base.switch,base.reader,lambda: None)
        self.auth = "Bearer "+token
        self.store = base.store
        self.records = [("codex","Local","https://relay.example/v1","cc-switch",False),
                        ("codex","cpa","https://relay.example/v1","Codex",False),
                        ("claude","OAuth","","cc-switch",True)]

    def state(self):
        with self.store.locked() as fd:
            return self.store.load(fd)[1]

    def test_roundtrip(self):
        before = self.state()
        with redirect_stdout(io.StringIO()):
            rows = snapshot(self.store,self.records,True)
            self.assertEqual(len(rows),2)
            self.assertEqual(rows,snapshot(self.store,self.records,True))
            self.assertEqual(self.state(),dict(before,**{FIELD:rows}))
            with self.assertRaises(ValueError):
                snapshot(self.store,[],undo="a"*64)
            snapshot(self.store,[],undo=checksum(rows))
        self.assertEqual(before,self.state())
        self.api.send.assert_not_called()

    def test_public_projection(self):
        p = self.root/"fixture.db"
        with sqlite3.connect(p) as c:
            c.execute("CREATE TABLE providers(app_type,name,category,id,settings_config)")
            c.execute("CREATE TABLE provider_endpoints(id,app_type,provider_id,url)")
            c.execute("INSERT INTO providers VALUES('codex','My relay','custom',1,?)",
                      (json.dumps({"private":"private-fixture"}),))
            c.execute("INSERT INTO provider_endpoints VALUES(1,'codex',1,'https://service.example/v1')")
            c.execute("INSERT INTO provider_endpoints VALUES(2,'claude',1,'https://wrong.example')")
            c.execute("INSERT INTO providers VALUES('codex','excluded-example','custom',2,'{}')")
        c.close()
        old = sha256(p.read_bytes()).digest()
        rows = list(database(p))
        self.assertEqual(len(rows),1)
        self.assertEqual(rows[0][2],"https://service.example/v1")
        self.assertNotIn("private-fixture",str(rows))
        self.assertNotIn("wrong.example",str(rows))
        self.assertEqual(old,sha256(p.read_bytes()).digest())
        self.assertFalse(address("https://example.org/v1?private=1"))
        self.assertFalse(address("https://example:@example.org"))
        self.assertFalse(address("http://127.0.0.1"))

    def test_client_projection(self):
        for d in [".codex",".claude"]:
            (self.root/d).mkdir()
        (self.root/".codex/config.toml").write_text(
            '[model_providers.cpa]\nbase_url="https://a.example/v1"\nprivate="do-not-copy"\n'
            '[model_providers.unlisted]\nbase_url="https://ignored.example"\n')
        (self.root/".claude/settings.json").write_text(json.dumps(
            {"env":{"ANTHROPIC_BASE_URL":"https://b.example","PRIVATE":"do-not-copy"}}))
        rows = list(clients(self.root))
        self.assertEqual([r[2] for r in rows],["https://a.example/v1","https://b.example"])
        self.assertNotIn("do-not-copy",str(rows))

    def test_separate_from_items_and_actions(self):
        with redirect_stdout(io.StringIO()):
            rows = snapshot(self.store,self.records,True)
        out = self.api.call("GET","/v2/overview",self.auth,{})
        self.assertEqual([r for r in out["items"] if r.get("directory_entry")],rows)
        self.assertTrue(all(not r.get("key") and not r.get("masked_key") for r in rows))
        with self.assertRaises(HttpError) as e:
            self.api.call("POST","/v2/items/"+rows[0]["id"]+"/check",self.auth,{"what":["models"]})
        self.assertEqual(e.exception.status,404)
        self.api.send.assert_not_called()

    def test_daily_budget(self):
        with self.store.locked() as fd:
            vid,state = self.store.load(fd)
            row = next(r for r in state["items"].values() if r["kind"]=="api_key" and r["base_url"])
            row["models_status"]["last_attempt_at"] = None
            row["quota_v5"]["checked_at"] = None
            self.store.save(fd,vid,state)
        path = "/v2/items/"+row["id"]+"/check"
        checks = {"what":["models","quota"]}
        for unsupported in [["probe"], ["models", "quota", "probe"]]:
            with self.assertRaises(HttpError) as blocked:
                self.api.call("POST", path, self.auth, {"what": unsupported})
            self.assertEqual(blocked.exception.status, 409)
        self.api.send.assert_not_called()
        self.api.call("POST",path,self.auth,checks)
        n = self.api.send.call_count
        self.assertGreaterEqual(n, 2)
        for args in [checks, {"what":["quota"]}, {"what":["models"]}]:
            with self.assertRaises(HttpError) as e:
                self.api.call("POST",path,self.auth,args)
            self.assertEqual(e.exception.status,429)
        self.assertEqual(n,self.api.send.call_count)
