"""What the Mac really sends the phone after each row of the verdict table, for a key that was green just before.

Prints one JSON object: the word lists (so the phone's can be compared) and, per row, the item as the phone gets it."""
import json
import unittest
from pathlib import Path

import usable
import scope_properties
from test_v38 import Base, listed
from test_v39 import document

TABLE = json.loads(Path(__file__).with_name("verdicts.json").read_text())


class Wire(Base):
    def runTest(self):
        pass

    def item(self):
        return next(i for i in self.api.call("GET", "/v2/overview", self.auth, {})["items"] if i["id"] == self.ident)

    def fresh(self, base):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            row = state["items"][self.ident]
            row.update(base_url=base, models=[], health=dict(state="unknown", detail="", checked_at=None),
                       models_status=dict(state="unchecked", last_success_at=None, last_attempt_at=None))
            for field in ("alive", "last_try", "usable"):
                row.pop(field, None)
            self.store.save(fd, vid, state)


def main():
    wire = Wire()
    wire.setUp()
    wire.api.reader = type("NoHosts", (), {"hosts": lambda self: []})()
    try:
        out = []
        recoveries = []
        for r in TABLE:
            wire.fresh("https://api.openai.com/v1")
            wire.read(200, listed("gpt-5"))
            wire.read(r["status"], r["body"] if isinstance(r["body"], dict) else {})
            out.append(dict(name=r["name"], status=r["status"], expect=r["expect"], grace=r["grace"], item=wire.item()))
            if r["name"].startswith(("review42-","review43-")) and r["expect"] == "limited":
                wire.read(200, listed("gpt-5"))
                recoveries.append(wire.item())
        relay = []
        for r in TABLE:
            wire.fresh("https://relay.example/v1")
            wire.prepare()
            wire.read(200, listed("gpt-5"))
            wire.read(r["status"], document(r["body"]))
            relay.append(wire.item())
        wire.fresh("https://api.openai.com/v1")
        sequence = []
        for status, body in [(200,listed("gpt-5")), (504,{}), (504,{}), (200,{}), (200,listed("gpt-5")),
                             (401,{"message":"此 key 已暂停"}), (200,{}), (200,listed("gpt-5")),
                             (403,{"message":"API key is disabled for listing models"}), (200,listed("gpt-5"))]:
            wire.read(status, body)
            sequence.append(wire.item())
        print(json.dumps(dict(rules=usable.RULES, rows=out, relay=relay, sequence=sequence,
                              recoveries=recoveries, properties=scope_properties.generate(TABLE)), ensure_ascii=False))
    finally:
        wire.doCleanups()


if __name__ == "__main__":
    main()
