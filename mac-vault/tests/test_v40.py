"""Offline invariants, against the real scheduler and persisted records."""
import time
import unittest
from unittest.mock import patch
from test_v38 import Base, listed, BAD
from v5_state import edit
from v5_api import VERIFY_SECONDS


class Rounds(Base):
    def configure(self, **fields):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            state["settings"]["refresh_minutes"] = 1440
            state["items"][self.ident].update(fields)
            self.store.save(fd, vid, state)

    def router(self, status, body, both, catalogue=(200, listed("openai/gpt-5"))):
        sent = []
        def send(row, path, payload, guard):
            self.assertIsNone(payload)
            sent.append(path)
            if path.endswith("/key"):
                return status, body
            if path.endswith("/credits"):
                return 200, {"data":{"total_credits":12,"total_usage":1}}
            return catalogue
        self.api.send = send
        self.configure(base_url="https://openrouter.ai/api/v1", tags=["付费"], verify_at=0,
                       watch_at=0 if both else time.time(), retry_at=0)
        self.api.refresh_due()
        self.assertEqual(sum(p.endswith("/key") for p in sent), 1)
        self.assertEqual(sum(p.endswith("/models") for p in sent), 1)
        return self.row()

    def test_three_sources_do_not_vote(self):
        ok = dict(data=dict(usage=0,limit=None))
        for both in [True,False]:
            accepted = self.router(200,ok,both,(503,{}))
            self.assertTrue(accepted["alive"]["ok"])
            self.assertEqual(accepted["last_try"]["misses"],0)
            prior = accepted["alive"]["at"]
            for i, (status,doc) in enumerate([(503,{}),(200,{"data":{}}),(200,dict(ok,success=False)),
                                               (200,dict(data=dict(usage=True))),(200,dict(data=dict(usage=1,success=False))),
                                               (200,dict(ok,errors=["error"]))],1):
                after = self.router(status,doc,both)
                self.assertEqual((after["last_try"]["proof"],after["last_try"]["misses"]),(prior,i))
                self.assertEqual(after["last_try"]["grace"], i==1)
            refused = self.router(200,dict(ok,success=False,**BAD),both)
            self.assertFalse(refused["alive"]["ok"])
            again = self.router(503,{},both)
            self.assertEqual(again["alive"],refused["alive"])
            self.assertFalse(again["last_try"]["grace"])
            paused = self.router(200,{"message":"此 key 已暂停，请到控制台恢复"},both)
            self.assertEqual(paused["alive"]["cause"],"paused_resume")
            self.assertEqual(self.router(200,{},both)["alive"],paused["alive"])
            restored = self.router(200,ok,both,(401,BAD))
            self.assertTrue(restored["alive"]["ok"])
            self.assertEqual(restored["last_try"]["misses"],0)

    def test_broken_catalogue_parser_is_not_an_account_failure(self):
        with patch("v5_checks.model_result",side_effect=KeyError("synthetic")):
            with self.assertLogs(level="WARNING") as logs:
                self.configure(base_url="https://openrouter.ai/api/v1",verify_at=0,watch_at=time.time())
                self.api.send=lambda *args: (200,{"data":{"usage":1}})
                self.api.refresh_due()
            self.assertNotIn("synthetic",str(logs.output))
            self.assertTrue(self.row()["alive"]["ok"])
            self.assertEqual(self.row()["last_try"]["misses"],0)

    def test_persisted_misses_and_reset(self):
        self.prepare()
        self.assertFalse(self.read(0,{})["last_try"]["grace"])
        item = self.read(200,listed("gpt-5"))
        for i,(code,doc) in enumerate([(504,{}),(504,{}),(200,{}),(200,listed()),(200,{"message":"系统维护中"})],1):
            row = self.read(code,doc)
            self.assertEqual(row["last_try"]["misses"],i)
            self.assertEqual(row["last_try"]["grace"],i==1)
            self.assertEqual(row["last_try"]["proof"],item["alive"]["at"])
        self.assertEqual(self.read(200,listed("gpt-5"))["last_try"]["misses"],0)
        self.assertEqual(self.read(403,{"message":"令牌已停用"})["alive"]["cause"],"paused")
        self.assertEqual(self.read(403,{"message":"模型已禁用"})["alive"]["cause"],"paused")
        for changed in (dict(base_url="https://new.example/v1"),dict(api_key="made-"+str(time.time_ns()))):
            self.read(504,{})
            with self.store.locked() as fd:
                vid,state=self.store.load(fd)
                row=edit(state,changed,state["items"][self.ident])
                self.assertFalse(set(row) & {"alive","last_try","verify_at"})
                self.store.save(fd,vid,state)

    def test_watcher_survives_failed_first_catalogue_and_independent_exception(self):
        self.configure(base_url="https://openrouter.ai/api/v1",watch_at=time.time(),verify_at=0)
        with self.store.locked() as fd:
            vid,state=self.store.load(fd)
            other=edit(state,dict(label="second",base_url="https://api.openai.com/v1",provider="other",
                                  api_key="made-"+str(time.time_ns())))
            other["watch_at"]=time.time()
            self.store.save(fd,vid,state)
        seen=[]
        def send(row,path,payload,guard):
            self.assertIsNone(payload)
            seen.append(row["id"])
            if path.endswith("/key"): return 200,dict(data={"usage":0})
            return (503,{}) if row["id"]==self.ident else (200,listed("gpt-5"))
        self.api.send=send
        for _ in range(2):
            with self.store.locked() as fd:
                vid,state=self.store.load(fd)
                for row in state["items"].values(): row["verify_at"]=0
                self.store.save(fd,vid,state)
            self.api.refresh_due()
            self.assertTrue(self.row()["alive"]["ok"])
        self.assertEqual(seen.count(other["id"]),2)
        self.assertEqual(seen.count(self.ident),4)
        calls=[]
        def boom(*args,**kw):
            calls.append(args[2])
            if len(calls)==1: raise KeyError("synthetic")
        with patch.object(self.api,"remote",side_effect=boom), patch.object(self.api,"verify_due",return_value=True):
            with self.assertLogs(level="WARNING") as captured:
                self.api.refresh_due()
            self.assertEqual(len(calls),2)
            self.assertNotIn("synthetic",str(captured.output))
            self.api.refresh_due()
            self.assertEqual(len(calls),4)
