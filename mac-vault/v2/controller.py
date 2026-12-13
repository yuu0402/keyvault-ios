"""单机离线可信控制器夹具；客户端不能提交权限快照、回执或成功标记。"""
import json
import sqlite3
import time
from contextlib import contextmanager
from dataclasses import asdict, dataclass, replace
from threading import RLock

from core import (DAILY_CALLS, INPUT_LIMIT, MODELS, OUTPUT_LIMIT, PLANS, STATEMENT,
                  FakeTransport, assess, conclusion, fresh, instant, notices, probe_for, timestamp)

TTL_NS = 8_000_000_000
NOW = "2026-12-12T10:00:00Z"


@dataclass(frozen=True)
class Grant:
    entry: str = "demo-a"
    vault: str = "fixture-vault"
    subject: str = "fixture-owner"
    device: str = "fixture-phone"
    account: str = "fixture-account"
    route: str = "fixture-local"
    provider: str = "new-api"
    generation: int = 1
    revision: int = 1
    active: bool = True
    models: tuple = MODELS
    models_state: str = "available"
    listed_at: str = NOW
    contract: bool = True
    created_at: str = "2026-11-12T10:00:00Z"
    expires_at: str = "2026-12-26T10:00:00Z"

    def binding(self):
        return (self.vault, self.subject, self.device, self.entry, self.account, self.route,
                self.provider, self.generation, self.revision)


class Authority:
    """Synthetic privileged side. Only this side can change grants or complete operations."""
    def __init__(self):
        self.lock = RLock()
        self._entries = {key: Grant(entry=key) for key in ("demo-a", "demo-b")}
        self._quota = {}
        self._sink = []
        self.sink_available = True
        self.observe("demo-a", {"state": "available", "source": "new-api", "generation": 1,
                                "display": "令牌剩余额度 5",
                                "last_success": {"display": "令牌剩余额度 5", "at": NOW}})

    def revise(self, entry, **changes):
        with self.lock:
            old = self._entries[entry]
            self._entries[entry] = replace(old, revision=old.revision + 1, **changes)
            self._quota.pop(entry, None)

    def remove(self, entry):
        self.revise(entry, active=False)

    def observe(self, entry, observation):
        with self.lock:
            self._quota[entry] = json.loads(json.dumps(observation))

    def _perform(self, grant, action):
        # Simulate completion in local memory. Never touch a real clipboard or service.
        if self.sink_available is not True or action not in ("copy", "use"):
            raise PermissionError("operation not completed")
        self._sink.append((grant.binding(), action))


@dataclass(frozen=True)
class Intent:
    grant: Grant
    day: str
    action: str
    model: str
    plan: str
    first: int
    issued: int
    deadline: int
    started: str

    def scope(self):
        return json.dumps([*self.grant.binding(), self.day, self.model, self.plan,
                           self.grant.contract, DAILY_CALLS, INPUT_LIMIT, OUTPUT_LIMIT])


class Controller:
    """A single trusted owner, with opaque local handles, never serialized to the UI."""
    def __init__(self, authority, clock, transport, monotonic=time.monotonic_ns, path=":memory:"):
        if type(transport) is not FakeTransport or type(authority) is not Authority:
            raise TypeError("fixed fixture required")
        self._auth, self._clock, self._ticks = authority, clock, monotonic
        self._transport = transport
        self._pending = {}
        self._db = sqlite3.connect(path, isolation_level=None, timeout=5)
        self._db.executescript("""
            CREATE TABLE IF NOT EXISTS fixture_calls(
                id INTEGER PRIMARY KEY, day TEXT, entry TEXT, model TEXT, scope TEXT,
                action TEXT, first_id INTEGER, confirmed TEXT, reserved TEXT, sent TEXT,
                completed TEXT, evidence TEXT);
            CREATE TABLE IF NOT EXISTS fixture_usage(binding TEXT, action TEXT, at TEXT);
        """)

    def close(self):
        self._pending.clear()
        self._db.close()

    @contextmanager
    def _tx(self):
        with self._auth.lock:
            self._db.execute("BEGIN IMMEDIATE")
            try:
                yield
                self._db.commit()
            except BaseException:
                self._db.rollback()
                raise

    def _grant(self, entry):
        grant = self._auth._entries.get(entry)
        if (not grant or grant.active is not True or grant.entry != entry or
                grant.vault != "fixture-vault" or grant.subject != "fixture-owner" or
                grant.device != "fixture-phone" or grant.account != "fixture-account" or
                grant.route != "fixture-local" or type(grant.generation) is not int or
                grant.generation < 1 or grant.provider != "new-api"):
            raise PermissionError("current grant unavailable")
        return grant

    def _target(self, entry, model, plan):
        g = self._grant(entry)
        now = instant(self._clock())
        if (g.provider != "new-api" or g.models_state not in ("available", "partial") or
                not fresh(g.listed_at, now) or type(model) is not str or model not in MODELS or
                type(g.models) is not tuple or model not in g.models or
                type(plan) is not str or plan not in PLANS or type(g.contract) is not bool):
            raise PermissionError("target unavailable")
        tick = self._ticks()
        return Intent(g, now.date().isoformat(), "", model, plan, 0, tick, tick + TTL_NS,
                      now.isoformat())

    def _check(self, it):
        g = self._grant(it.grant.entry)
        if it.action in ("probe", "retest"):
            current = self._target(g.entry, it.model, it.plan)
            now = instant(current.started)
        else:
            now = instant(self._clock())
        if g != it.grant or now.date().isoformat() != it.day or now < instant(it.started):
            raise PermissionError("binding changed")
        if not it.issued <= self._ticks() < it.deadline:
            raise TimeoutError("expired")
        return now.isoformat()

    def _view(self, it):
        rows = self._db.execute(
            "SELECT id,scope,completed,evidence FROM fixture_calls "
            "WHERE day=? AND entry=? AND model=? ORDER BY id",
            (it.day, it.grant.entry, it.model)).fetchall()
        samples = [dict(id=n, at=at, **json.loads(data)) for n, key, at, data in rows
                   if key == it.scope() and data is not None]
        used = self._db.execute("SELECT count(*) FROM fixture_calls WHERE day=?", (it.day,)).fetchone()[0]
        future = self._db.execute("SELECT 1 FROM fixture_calls WHERE day>? LIMIT 1",
                                  (it.day,)).fetchone()
        verdict, reason = conclusion(samples)
        # Pinned synthetic declaration only; never used as a brand/response verdict.
        statement = None
        if (it.grant == Grant() and it.model == "demo-other" and it.plan == "strict-1"
                and it.day == "2026-12-12"):
            statement = dict(label=STATEMENT, at=instant(NOW).isoformat(), scope="fixture-only")
        action = None
        if used < DAILY_CALLS and not future:
            if not rows and not statement:
                action = "probe"
            elif len(rows) == len(samples) == 1 and samples[0]["check"] == "enum_violation":
                action = "retest"
        return dict(entry=it.grant.entry, model=it.model, plan=it.plan, day=it.day,
                    verdict=verdict, reason=reason, statement=statement, evidence=samples,
                    next_action=action, day_calls=used, day_limit=DAILY_CALLS,
                    max_input_tokens=INPUT_LIMIT, max_output_tokens=OUTPUT_LIMIT)

    def review(self, entry, model, plan="strict-1"):
        with self._tx():
            return self._view(self._target(entry, model, plan))

    def _put(self, stage, it, *extra):
        handle = object()
        self._pending[handle] = (stage, it, *extra)
        return handle

    def _take(self, handle, stage):
        data = self._pending.pop(handle, None)
        if not data or data[0] != stage:
            raise PermissionError("unknown, cancelled or spent handle")
        return data[1:]

    def cancel(self, handle):
        with self._auth.lock:
            self._pending.pop(handle, None)

    def offer(self, entry, model, plan="strict-1"):
        with self._tx():
            it = self._target(entry, model, plan)
            view = self._view(it)
            action = view["next_action"]
            if not action:
                raise PermissionError("no action available")
            first = view["evidence"][0]["id"] if action == "retest" else 0
            return view, self._put("offer", replace(it, action=action, first=first))

    def confirm(self, offer, action):
        """Called only on a new explicit click. The offer cannot be refreshed by a click."""
        with self._tx():
            it, = self._take(offer, "offer")
            if action != it.action or self._view(it)["next_action"] != action:
                raise PermissionError("stale action")
            return self._put("confirmed", it, self._check(it))

    def reserve(self, confirmation):
        with self._tx():
            it, confirmed = self._take(confirmation, "confirmed")
            view = self._view(it)
            if view["next_action"] != it.action or (it.first and view["evidence"][0]["id"] != it.first):
                raise PermissionError("no budget or stale confirmation")
            at = self._check(it)
            call = self._db.execute(
                "INSERT INTO fixture_calls(day,entry,model,scope,action,first_id,confirmed,reserved) "
                "VALUES(?,?,?,?,?,?,?,?)",
                (it.day, it.grant.entry, it.model, it.scope(), it.action, it.first, confirmed, at))
            return self._put("reserved", it, call.lastrowid)

    def dispatch(self, reservation):
        # No callback between final check and simulated start. Authority lock serializes revocation.
        with self._tx():
            it, row = self._take(reservation, "reserved")
            req = probe_for(it.model, it.plan)
            changed = self._db.execute(
                "UPDATE fixture_calls SET sent=? WHERE id=? AND scope=? AND sent IS NULL",
                (self._check(it), row, it.scope())).rowcount
            if changed != 1:
                raise PermissionError("reservation unavailable")
            self._check(it)
            response = self._transport._send(req, it.plan)
            return self._put("sent", it, row, req, response)

    def finish(self, pending):
        # Only normalized evidence may commit. Discard the consumed result on any failure.
        with self._tx():
            it, row, req, response = self._take(pending, "sent")
            sample = assess(response, req, it.grant.contract)
            if response is None:
                sample = {"check": "transport_error"}
            data = json.dumps(sample)
            changed = self._db.execute(
                "UPDATE fixture_calls SET evidence=?,completed=? WHERE id=? AND scope=? "
                "AND sent IS NOT NULL AND completed IS NULL",
                (data, self._check(it), row, it.scope())).rowcount
            if changed != 1:
                raise PermissionError("result unavailable")
            view = self._view(it)
            self._check(it)
            return view

    def run(self, confirmation):
        return self.finish(self.dispatch(self.reserve(confirmation)))

    def begin_use(self, entry, action):
        with self._auth.lock:
            if action not in ("copy", "use"):
                raise ValueError("only explicit local copy or use")
            g = self._grant(entry)
            now, tick = instant(self._clock()), self._ticks()
            it = Intent(g, now.date().isoformat(), action, "", "", 0, tick, tick + TTL_NS,
                        now.isoformat())
            return self._put("operation", it)

    def complete_use(self, operation):
        with self._tx():
            it, = self._take(operation, "operation")
            self._check(it)
            self._auth._perform(it.grant, it.action)
            at = self._check(it)
            self._db.execute("INSERT INTO fixture_usage VALUES(?,?,?)",
                             (json.dumps(it.grant.binding()), it.action, at))
            self._check(it)

    def reminders(self, entry, thresholds=None):
        with self._tx():
            g = self._grant(entry)
            now = instant(self._clock())
            rows = self._db.execute("SELECT at FROM fixture_usage WHERE binding=? "
                                    "AND action IN ('copy','use')", (json.dumps(g.binding()),))
            times = (timestamp(row[0]) for row in rows)
            last = max((t for t in times if t and t <= now), default=None)
            return notices(g, self._auth._quota.get(entry), last.isoformat() if last else None,
                           now, thresholds or {})
