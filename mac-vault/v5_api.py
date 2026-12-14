"""V5 authenticated operations. Long I/O never owns the encrypted store lock."""
from base64 import b64decode, b64encode
from contextlib import contextmanager
from copy import deepcopy
from datetime import datetime, timedelta
from hashlib import sha256
import re
import logging
import secrets
import subprocess
import threading
import time
from urllib.parse import unquote, urlsplit

from vault import API, Rate, HttpError, bounded, encoded, require_device
from vault_data import MODEL, PublicFields, label, strict_json, VaultError
from vault_upstream import RefreshGuard, RefreshExpired
from v5_checks import Call, check, complete, DENIED, FIXED, short_verdict, conversational, settle as commit_verification
from v5_sources import valid_path, sync, view
from usable import CAP, FATAL, direct_site, note as note_usable, plan, stability_host
from v5_state import (DEFAULTS, RANGES, alerts, canon, clean, edit, fail, fields, item_view, reserve_fingerprint, site,
                      now, require, upgrade, watching, transitions, testable, relay, duplicate_groups, blank_quota, obsolete, wallets)

DIRECT = {"/v2/" + p for p in ("overview", "items", "settings", "ccswitch/rollback", "check-all", "sources", "backup",
                               "verify")}
VERIFY_SECONDS = 1800  # every key and its model list are read again, free of charge, this often
ASK_SECONDS = 300      # opening the App or pulling down may bring that forward, no closer than this
PATH = re.compile(r"/v2/(?:(items)/([a-f0-9]{32})/(check|test|update|delete|activate)|"
                  r"(sources)/([a-f0-9]{32})/(sync|delete|reveal)|(alerts)/([A-Za-z0-9_%:-]{1,180})/(dismiss))")
ALL = ("models", "quota", "probe")
LOCAL_ROUTES = frozenset({
    "/v2/overview", "/v2/settings", "/v2/alerts/:id/dismiss",
    "/v2/items", "/v2/items/:id/update", "/v2/items/:id/delete",
    "/v2/sources", "/v2/sources/:id/delete", "/v2/backup",
})
LOCAL_DETAIL = "本地模式不外呼，已停用在线检查、来源同步与内容读取、配置切换。"
LOCATION_TAG = b"local-locations:v1\x00"


def route(path):
    if path in DIRECT:
        return path
    match = PATH.fullmatch(path)
    if match:
        group, ident, op = [v for v in match.groups() if v]
        return "/v2/" + group + "/:id/" + op
    return "-"


def notify():
    subprocess.run(("/usr/bin/osascript", "-e", 'display notification "有新的提醒，请打开钥匙库查看。" with title "个人钥匙库"'),
                   timeout=4, capture_output=True)


def checked_model(value, privacy):
    require(isinstance(value, str) and MODEL.fullmatch(value) and privacy.safe(value))
    return value


def deadline_run(work, guard):
    result, done = [], threading.Event()

    def run():
        try:
            result.append((True, work()))
        except Exception as exc:
            result.append((False, exc))
        finally:
            done.set()

    threading.Thread(target=run, daemon=True).start()
    # Thread.start() can return before the target runs. Ownership has already
    # transferred, including when the deadline elapsed during thread creation.
    if hasattr(guard, "lane_owner"):
        guard.lane_owner.set()
    if not done.wait(max(0, guard.deadline - guard.clock())):
        guard.cancelled.set()
        raise RefreshExpired
    ok, value = result[0]
    if not ok:
        raise value
    return value


class Service(API):
    record_usage = True
    local_only = False
    owner_local = False  # set only by the Mac's own command line, never by a request
    version = "5"
    online = False
    balance_scheduler = False

    def __init__(self, store, upstream, send, switch, reader, notifier=None):
        super().__init__(store, upstream)
        self.send, self.switch, self.reader, self.notifier = send, switch, reader, notifier
        self.reveals = Rate(20, 40)
        self.batch = threading.Lock()
        self.stop = threading.Event()
        self.wake = threading.Event()
        self.asked = 0
        self.lanes = threading.BoundedSemaphore(3)
        self.busy_until = {}

    def switch_status(self, state):
        if not self.local_only:
            return self.switch.status(state)
        return dict(available=False, detail=LOCAL_DETAIL, can_rollback=False,
                    last_backup_at=None, last_switch=None,
                    claude=dict(current_name="", item_id=None), codex=dict(current_name="", item_id=None))

    def settings_view(self, state):
        settings = state["settings"]
        return dict(settings, daily_check=False) if self.local_only or self.online else settings

    def save(self, fd, vid, state, guard=None):
        visible, fresh = alerts(state, now(), include_sources=not self.local_only)
        self.store.save(fd, vid, state, before_replace=guard.check if guard else lambda: None)
        # No production notifier in this release. Preserve saved preferences and the
        # injectable callback for offline tests and a future opt-in.
        if self.notifier is not None and fresh and state["settings"]["mac_notify"]:
            def send():
                try:
                    self.notifier()
                except (OSError, subprocess.SubprocessError):
                    pass
            threading.Thread(target=send, daemon=True).start()
        return visible

    def call(self, method, target, authorization, body=None):
        if not target.startswith("/v2/"):
            return super().call(method, target, authorization)
        try:
            return self.dispatch_v2(method, target, authorization, body, time.monotonic() + 58)
        except RefreshExpired:
            raise HttpError(504) from None
        except (ValueError, OverflowError, TypeError, RecursionError):
            raise HttpError(400) from None

    def dispatch_v2(self, method, path, auth, body, deadline):
        with self.store.locked() as fd:
            vid, state = self.store.load(fd)
            device = require_device(state, auth)
            template = route(path)
            require(template != "-", 404)
            require(method == ("GET" if path == "/v2/overview" else "POST"), 405)
            require(isinstance(body, dict))
            if self.local_only and template not in LOCAL_ROUTES:
                fail(409, "local_only", LOCAL_DETAIL)
            prior = deepcopy(state)
            upgrade(state)
            items, sources = state["items"], state["sources"]
            privacy = PublicFields(items.values())
            group, ident, op = path.split("/")[2], None, None
            if path not in DIRECT:
                ident, op = path.split("/")[3:]
                ident = unquote(ident)
            result = {}
            if group == "verify":
                # Only free reads are queued; the watcher does them, never a model request.
                fields(body, ())
                require(self.online, 409)
                self.verify_now()
                return {"queued": True}
            if group == "backup":
                # The phone encrypts before sending; this service only ever holds the ciphertext.
                fields(body, ("blob", "count", "previous"))
                if "blob" in body:
                    blob, count = body["blob"], body.get("count")
                    require(isinstance(blob, str) and len(blob) <= 48_000 and re.fullmatch(r"[A-Za-z0-9+/]*={0,2}", blob))
                    # An empty phone must never replace a copy that holds something.
                    require(bool(blob) and type(count) is int and 0 < count <= 100_000)
                    if state.get("phone_backup"):
                        held = dict(state.get("phone_backup_meta") or {}, blob=state["phone_backup"])
                        prior["phone_backup_previous"] = state["phone_backup_previous"] = held
                    meta = dict(count=count, at=now())
                    prior["phone_backup"] = state["phone_backup"] = blob
                    prior["phone_backup_meta"] = state["phone_backup_meta"] = meta
                    self.store.save(fd, vid, prior)
                meta, older = state.get("phone_backup_meta") or {}, state.get("phone_backup_previous") or {}
                blob = older.get("blob", "") if body.get("previous") is True else state.get("phone_backup", "")
                return {"blob": blob, "count": meta.get("count"), "at": meta.get("at"),
                        "previous_count": older.get("count"), "previous_at": older.get("at"),
                        "has_previous": bool(older.get("blob"))}
            if group == "overview":
                fields(body, ())
                cc = self.switch_status(state)
                visible, _ = alerts(state, now(), include_sources=not self.local_only)
                if state != prior:
                    state["alerts"] = prior.get("alerts", {})
                    visible = self.save(fd, vid, state)
                duplicates = duplicate_groups(items)
                result = dict(server=dict(version=self.version, now=now(), last_daily_run=state["last_daily_run"]),
                              items=[item_view(row, cc, privacy, duplicates) for row in items.values()],
                              alerts=visible, ccswitch=cc, settings=self.settings_view(state),
                              sources=(self.location_views(vid, state) if self.local_only
                                       else list(map(view, sources.values()))),
                              hosts=[] if self.local_only else self.reader.hosts())
                if self.online:
                    result["server"].update(mode="online", local_only=False, build=26, directory_linking=True)
                    # Keep directory labels independent of actual items; reveal them again on unlink.
                    linked = {r.get("directory_id") for r in items.values() if r["kind"] == "api_key"}
                    result["items"].extend(d for d in state.get("directory_v7", []) if d["id"] not in linked)
                if self.local_only:
                    result["server"].update(mode="local", local_only=True)
                # Bound history independently of the existing list limit. Never
                # discard stored data or return an incomplete set of keys.
                result = clean(result, privacy)
                cap = 2 * 1024 * 1024
                for limit in (168, 84, 42, 21, 10, 2):
                    if len(encoded(result)) <= cap:
                        break
                    for item in result["items"]:
                        if len(item.get("runs", [])) > limit:
                            item["runs"] = item["runs"][-limit:]
                        q = item.get("quota", {})
                        history = q.get("history", [])
                        if len(history) > limit:
                            q["history"] = history[-limit:]
                if len(encoded(result)) > cap:
                    # Prefer every verdict to dropping a key. Keep full proofs
                    # encrypted; a single-item read can retrieve them on demand.
                    for item in result["items"]:
                        for fp in item.get("fingerprints", []):
                            fp.pop("evidence", None)
                return bounded(result, cap)
            if group == "check-all":
                if self.online:
                    fail(409, "manual_only", "请在钥匙详情中单独刷新。")
                fields(body, ())
                elapsed = time.time() - state.get("last_batch", 0)
                if elapsed < 600 or self.batch.locked():
                    err = HttpError(429)
                    err.retry = max(1, int(601 - elapsed)) if elapsed < 600 else 60
                    raise err
                require(self.batch.acquire(False), 429)
                try:
                    state["last_batch"] = time.time()
                    self.save(fd, vid, state)
                    threading.Thread(target=self.batch_run, args=(False,), daemon=True).start()
                except Exception:
                    self.batch.release()
                    raise
                return {"started": True}
            if group == "settings":
                fields(body, DEFAULTS)
                for k, v in body.items():
                    require(type(v) is type(DEFAULTS[k]))
                    if k in RANGES:
                        require(RANGES[k][0] <= v <= RANGES[k][1])
                if self.local_only and body.get("daily_check"):
                    fail(409, "local_only", LOCAL_DETAIL)
                state["settings"].update(body)
                result["settings"] = self.settings_view(state)
            elif group == "alerts":
                fields(body, ())
                alerts(state, now(), include_sources=not self.local_only)
                require(ident in state["alerts"] and
                        not (self.local_only and state["alerts"][ident].get("source_id")), 404)
                state["alerts"][ident]["dismissed"] = True
            elif group == "ccswitch" or op == "activate":
                row = None
                if group == "ccswitch":
                    fields(body, ())
                else:
                    fields(body, ("app", "model"), ("app",))
                    require(body["app"] in ("claude", "codex"))
                    row = items.get(ident)
                    require(row, 404)
                    if self.online:
                        q = row["quota_v5"]
                        empty = (q["state"] == "available" and not obsolete(row) and not q["unlimited"]
                                 and all(w.get("remaining") is not None and w["remaining"] <= 0
                                         for w in wallets(q) or [q]))
                        expired = any(t and t <= now() for t in (row.get("expires_at"), q.get("expires_at")))
                        if empty or expired or q.get("platform_available") is False or row["health"]["state"] == "error":
                            fail(409, "unavailable", "线路已不可用，请刷新后重选。")
                    if "model" in body:
                        checked_model(body["model"], privacy)
                saved = []
                def commit():
                    require(time.monotonic() < deadline, 504)
                    self.store.save(fd, vid, state)
                    saved.append(True)
                try:
                    backup = self.switch.operate(state, vid, commit, row, body.get("app"), body.get("model"))
                except Exception:
                    if saved:
                        self.store.save(fd, vid, prior)
                    raise
                result["ccswitch"] = self.switch_status(state)
                if backup:
                    result["backup_id"] = backup
                return clean(result, privacy)
            elif group == "items":
                row = items.get(ident)
                if ident:
                    require(row, 404)
                if self.online and op == "update" and body.keys() & {"auto_model", "auto_models"}:
                    fail(409, "manual_only", "仅支持手动识别。")
                if op in (None, "update"):
                    if self.online and row and row["base_url"] and "base_url" in body:
                        destination = body["base_url"]
                        require(isinstance(destination, str))
                        if urlsplit(destination).hostname != urlsplit(row["base_url"]).hostname and not body.get("api_key"):
                            fail(409, "new_origin", "更换服务域名时请重新填写对应的 API Key。")
                    directory = None
                    if self.online and op is None and "directory_id" in body:
                        body = dict(body)
                        selected = body.pop("directory_id")
                        require(isinstance(selected, str) and bool(selected))
                        directory = next((d for d in state.get("directory_v7", []) if d["id"] == selected), None)
                        require(directory is not None, 404)
                        if directory.get("login_only") or any(i.get("directory_id") == selected for i in items.values()):
                            fail(409, "unavailable", "此线路已关联或仅支持账号登录，请刷新。")
                    if not self.online:
                        require(not body.keys() & {"watch", "balance_token", "balance_user", "balance_mode", "balance_scale", "balance_unit"})
                    previous = row
                    try:
                        row = edit(state, body, row)
                        if directory:
                            url = directory["base_url"]
                            if not row["base_url"] or (url and canon(url, row["provider"]) != row["base_url"]):
                                fail(409, "wrong_route", "请确认并填写这条线路的服务地址。")
                            row["directory_id"] = directory["id"]
                        elif previous and previous["base_url"] != row["base_url"]:
                            row.pop("directory_id", None)
                    except VaultError:
                        raise HttpError(400) from None
                    privacy = PublicFields(items.values())
                    result["item"] = item_view(row, self.switch_status(state), privacy, duplicate_groups(items))
                elif op == "delete":
                    fields(body, ["confirm"])
                    require(body.get("confirm") == ident)
                    cc = self.switch_status(state)
                    result = dict(deleted=True, was_in_use=any(cc[a]["item_id"] == ident for a in ("claude", "codex")))
                    del items[ident]
                    if self.local_only:
                        self.unlink_locations(vid, state, ident)
                    for source in sources.values():
                        if source["item_id"] == ident:
                            source["item_id"] = None
                else:
                    require(row["kind"] == "api_key", 409)
                    if "model" in body:
                        checked_model(body["model"], privacy)
                    if self.online and op in ("check", "test"):
                        require(testable(row), 409)
                        if op == "check" and body == {"what": ["evidence"]}:
                            return {"item": item_view(row, self.switch_status(state), privacy, duplicate_groups(items))}
                    if op == "test":
                        fields(body, ("model", "prompt", "max_tokens"), ("model", "prompt"))
                        require(row["base_url"], 409)
                        require(isinstance(body["prompt"], str) and 0 < len(body["prompt"]) <= 2000
                                and privacy.safe(body["prompt"]))
                        n = body.get("max_tokens", 256)
                        require(type(n) is int and 1 <= n <= (1024 if self.online else 4096))
                    else:
                        fields(body, ("what", "model"), ("what",))
                        what = body["what"]
                        if self.online and what in (["fingerprint"], ["auth"], ["catalog"], ["usable"], ["stability"]):
                            if what == ["stability"]:
                                require(stability_host(urlsplit(row["base_url"]).hostname or ""), 409)
                                require(isinstance(body.get("model"), str)
                                        and (not row["models"] or body["model"] in plan(row)), 409)
                            elif what == ["fingerprint"]:
                                require(relay(row) and body.get("model") in row["models"], 409)
                            elif what == ["auth"]:
                                require(not relay(row) and ("model" not in body or chat_model(body["model"])), 409)
                            else:
                                require("model" not in body)
                        else:
                            if self.online:
                                require(isinstance(what, list) and "probe" not in what, 409)
                            require(isinstance(what, list) and 0 < len(what) <= 3 and all(x in ALL for x in what))
                    if state != prior:
                        self.save(fd, vid, state)
            elif self.local_only:
                # Never fall through to the source creation / implicit sync path.
                require(group == "sources" and op in (None, "delete"), 409)
                result = self.edit_location(vid, state, privacy, ident, body)
            else:
                if not ident:
                    fields(body, ("label", "host", "path", "item_id"), ("label", "host", "path"))
                    require(len(sources) < 32, 409)
                    try:
                        name = label(body["label"])
                    except VaultError:
                        raise HttpError(400) from None
                    if self.online:
                        require(self.reader.accepts(body["host"], body["path"]), 400)
                    else:
                        require(body["host"] in self.reader.hosts() and valid_path(body["path"]))
                    require(all(privacy.safe(v) for v in (name, body["host"], body["path"])))
                    require(body.get("item_id") is None or body["item_id"] in items, 404)
                    require(not any((s["host"], s["path"]) == (body["host"], body["path"]) for s in sources.values()), 409)
                    ident = secrets.token_hex(16)
                    sources[ident] = dict(id=ident, label=name, host=body["host"], path=body["path"],
                                          item_id=body.get("item_id"), state="never", detail="还没同步",
                                          changed_at=None, synced_at=None, size=0, fingerprint="")
                    if self.online:
                        sources[ident]["enrolled_export"] = True
                    self.save(fd, vid, state)
                    op = "sync"
                require(ident in sources, 404)
                source = sources[ident]
                if self.online and op != "delete":
                    require(source.get("enrolled_export") is True, 409)
                if op == "delete":
                    fields(body, ("confirm",))
                    require(body.get("confirm") == ident)
                    del sources[ident]
                    result["deleted"] = True
                elif op == "reveal":
                    fields(body, ())
                    self.reveals.spend(device)
                    require("content" in source, 409)
                    return {"content": source["content"].encode()[:16384].decode(errors="ignore")}
                elif path != "/v2/sources":
                    fields(body, ())
            if op not in ("check", "test", "sync"):
                visible = self.save(fd, vid, state)
                if group in ("alerts", "settings"):
                    result["alerts"] = visible
                return clean(result, privacy)
            expected = deepcopy(state[group][ident])
        return self.remote(vid, group, ident, op, body, deadline, auth, expected)

    def remote(self, vid, group, ident, op, body, deadline, auth=None, expected=None):
        if self.local_only:
            fail(409, "local_only", LOCAL_DETAIL)

        # Acquire before any durable reservation. On timeout the background
        # operation owns its lane until it actually exits.
        require(self.lanes.acquire(False), 503)
        started = threading.Event()
        try:
            return self._remote(vid, group, ident, op, body, deadline, auth, expected, started)
        finally:
            if not started.is_set():
                self.lanes.release()

    def _remote(self, vid, group, ident, op, body, deadline, auth, expected, started):
        def load(fd):
            current, state = self.store.load(fd)
            if auth is not None:
                require_device(state, auth)
            require(current == vid and ident in state[group], 404)
            upgrade(state)
            return state, state[group][ident], PublicFields(state["items"].values())

        probing = self.online and op == "check" and body.get("what") in (["usable"], ["stability"])
        with self.store.locked() as fd:
            state, row, privacy = load(fd)
            require(expected is None or expected == row, 409)
            before = deepcopy(row)
            if probing:
                # The App and the command line are separate processes: never ask one key's models twice at once.
                moment = time.time()
                claims = {k: t for k, t in state.get("probing", {}).items() if t > moment}
                if ident in claims:
                    fail(429, "probing", "这把钥匙正在实测，请稍候。")
                require(testable(row), 409)
                claims[ident] = moment + 75
                state["probing"] = claims
                self.save(fd, vid, state)
            if self.online and op == "sync":
                require(row.get("enrolled_export") is True, 409)
            what = list(dict.fromkeys(body.get("what", [])))
            scheduled = self.online and auth is None and op == "check" and not self.owner_local
            if self.online and op in ("check", "test"):
                require(group == "items" and testable(row), 409)
                if op == "check":
                    require("probe" not in what, 409)
                    if "fingerprint" in what:
                        require(auth is not None and what == ["fingerprint"] and relay(row)
                                and body.get("model") in row["models"] and chat_model(body["model"]), 409)
                        checked_model(body["model"], privacy)
            manual_slot = None
            if self.online and op == "check" and "quota" in what:
                wait = max(row.get("cooldown_until", 0), row.get("retry_at", 0)) - time.time()
                if wait > 0:
                    err = HttpError(429)
                    err.retry = int(wait) + 1
                    raise err
            if scheduled:
                require(group == "items" and what in (["quota"], ["verify"]) and expected is not None and watching(row), 409)
                moment = time.time()
                prior_watch = row.get("watch_at")
                # Reserve durably before I/O, including failures and restarts.
                if what == ["verify"]:
                    require(self.verify_due(row, moment), 429)
                    row["verify_at"] = moment
                else:
                    require(self.due(row, moment, self.interval(state)) and not self.held(row.get("retry_at", 0), moment), 429)
                    row["watch_at"] = moment
                    if direct_site(site(row)):
                        row["verify_at"] = moment
                before = deepcopy(row)
                self.store.save(fd, vid, state)
            elif self.online and op == "check" and what in (["fingerprint"], ["auth"], ["catalog"], ["usable"],
                                                           ["stability"]):
                # Explicit manual requests never touch the automatic budget.
                if what == ["catalog"]:
                    what = ["models"]
                if what == ["fingerprint"]:  # written down before anything is sent
                    reserve_fingerprint(row, body["model"])
                    before["fp_today"] = row["fp_today"]
                    self.save(fd, vid, state)
            elif self.online and op == "check" and row["base_url"]:
                # Reserve before I/O under the store lock. One local-day slot per key and check.
                day = datetime.now().date().isoformat()
                slot = sha256(("example-probe:" + row["key"]).encode()).hexdigest()
                slots = {k: v for k, v in state.get("daily_jobs_v7", {}).items() if v["day"] >= day}
                done = set(slots.get(slot, {}).get("what", []))
                # Only explicit manual jobs count. checked_at includes automatic failures.
                stamp = row["models_status"].get("last_attempt_at")
                if stamp and datetime.fromisoformat(stamp).astimezone().date().isoformat() >= day:
                    done.add("models")
                what = [task for task in what if task not in done]
                if not what:
                    fail(429, "daily_limit", "这些项目今天已检查，明天再试。")
                slots[slot] = dict(day=day, what=sorted(done.union(what)))
                state["daily_jobs_v7"] = slots
                manual_slot = slot
                self.save(fd, vid, state)
            elif "probe" in what and row["base_url"]:
                slot = sha256(("example-probe:" + row["key"]).encode()).hexdigest()
                day = now()[:10]
                ledger = "probe_budget"
                budget = state.setdefault(ledger, {})
                if any(d >= day for d in budget.get(slot, [])):
                    what.remove("probe")
                    if not what:
                        fail(429, "probe_daily", "今天已经检测过这把钥匙，明天再试。")
                else:
                    state[ledger] = {k: v for k, v in budget.items() if any(d >= day for d in v)}
                    state[ledger][slot] = [day]
                    self.save(fd, vid, state)

        def validate(fd, metadata=()):
            state, latest, privacy = load(fd)
            if probing:  # a balance tick may touch the row meanwhile; the credential must not
                require((latest["key"], latest["base_url"]) == (before["key"], before["base_url"]), 409)
            else:
                require(latest == before, 409)
            require(all(privacy.safe(x) for x in metadata), 409)
            return state, latest, privacy

        @contextmanager
        def authorize(metadata):
            with self.store.locked() as fd:
                validate(fd, metadata)
                yield

        guard = RefreshGuard(authorize, max(0, deadline - time.monotonic()))
        guard.lane_owner = started
        call = None if op == "sync" else Call(row, self.send, guard)
        if call is not None:
            call.scheduled = scheduled
            call.timeline = self.online
            call.stream = self.online and op == "test"
        def settle(state, target):
            # Return reservations for phases never dispatched (e.g. DNS failure).
            if not self.online or op != "check":
                return
            if manual_slot:
                entry = state["daily_jobs_v7"].get(manual_slot)
                if entry and entry["day"] == day:
                    pending = set(what) - guard.sent
                    entry["what"] = sorted(set(entry["what"]) - pending)
            if "quota" not in what:
                return
            if "quota" not in guard.sent:
                if scheduled:
                    if prior_watch is None:
                        target.pop("watch_at", None)
                    else:
                        target["watch_at"] = prior_watch
                # Unsupported vendors have no endpoint; do not spin every minute.
                delay = self.interval(state) if target["quota_v5"]["state"] == "unsupported" else 30
                target["retry_at"] = time.time() + delay
            else:
                target.pop("retry_at", None)
                if manual_slot:
                    tomorrow = datetime.now().date() + timedelta(days=1)
                    target["manual_after"] = datetime.combine(tomorrow, datetime.min.time()).astimezone().isoformat()

        def work():
            try:
                if op == "sync":
                    sync(row, self.reader, guard)
                elif op == "check":
                    check(row, call, what, body.get("model"), privacy.safe)
                else:
                    return complete(call, body["model"], body["prompt"], body.get("max_tokens", 256), privacy.safe)
            finally:
                self.lanes.release()
        def release():
            if not probing:
                return
            with self.store.locked() as fd:
                current_id, state = self.store.load(fd)
                if current_id == vid and state.get("probing", {}).pop(ident, None) is not None:
                    self.store.save(fd, vid, state)

        expired = False
        try:
            answer = deadline_run(work, guard)
            with self.store.locked() as fd:
                guard.check()
                state, latest, current = validate(fd)
                if op == "test":
                    if answer["ok"]:
                        commit_verification(row, "ok", None)
                        row["last_used_at"] = now()
                        row["health"] = dict(state="ok", detail="测试成功", checked_at=now())
                    elif answer.get("cause") in FATAL:
                        commit_verification(row, "dead", answer["cause"])
                if self.online and group == "items":
                    measured = answer if op == "test" else getattr(call, "fixed_answer", None)
                    if measured is None and op == "test":
                        for flag in ("cause", "think_only", "reasoned"):
                            answer.pop(flag, None)
                    if measured is not None:
                        name = body["model"] if op == "test" else row["probe_v5"]["model"]
                        standard = op == "check" or (body["prompt"] == FIXED[0] and body.get("max_tokens") in (24, CAP))
                        if op == "test":
                            note_usable(row, name, measured["ok"], getattr(guard, "first_ms", None),
                                        measured.get("latency_ms"), measured.get("cause"))
                        if relay(row):
                            verdict, reason = short_verdict(measured, name, standard)
                        else:
                            verdict = "match" if measured["ok"] and standard else "insufficient"
                            reason = "官方线路只记录本次测速，不做指纹判断。" if measured["ok"] else measured["message"]
                        for flag in ("cause", "think_only", "reasoned"):
                            measured.pop(flag, None)
                        measured.update(first_ms=getattr(guard, "first_ms", None) if measured["ok"] else None,
                                      verdict=verdict, reason=reason)
                        point = {k: measured.get(k) for k in ("ok", "latency_ms", "first_ms",
                                 "input_tokens", "output_tokens", "verdict", "reason")}
                        point.update(at=now(), model=name, kind="short" if standard else "single")
                        remember(state, row, point)
                    if getattr(call, "identity", None):
                        p = call.identity
                        remember(state, row, dict(kind="probe", model=p["model"], at=p["checked_at"],
                            ok=p["verdict"] not in ("unavailable", "unsupported"), verdict=p["verdict"],
                            reason=p["summary"], first_ms=p["first_ms"], latency_ms=p["latency_ms"]))
                    settle(state, row)
                    if "quota" in what:
                        # Keep encrypted rows bounded even for hundreds of keys.
                        max_samples = max(8, 24000 // max(1, len(state["items"])))
                        row["quota_v5"]["history"] = row["quota_v5"]["history"][-max_samples:]
                    transitions(before, row, state["settings"])
                if probing:
                    # Put only what the probe learned onto the row as it is now.
                    for field in ("usable", "health", "alive", "last_try", "models", "models_status", "stability", "size_limit"):
                        if field in row:
                            latest[field] = row[field]
                    row = latest
                state[group][ident] = row
                self.save(fd, vid, state, guard)
                if auth is None:
                    return clean(answer, current) if op == "test" else None
                if op == "sync":
                    answer = {"source": view(row)}
                if op == "check":
                    answer = {"item": item_view(row, self.switch_status(state), current, duplicate_groups(state["items"]))}
                return clean(answer, current)
        except RefreshExpired:
            expired = True
            guard.cancelled.set()
            if self.online and op == "check" and what == ["verify"]:
                with self.store.locked() as fd:
                    state, latest, _ = validate(fd)
                    commit_verification(latest, *(call.account or ("unconfirmed", "temporary")))
                    self.save(fd, vid, state)
            if self.online and op == "check" and "quota" in what:
                with self.store.locked() as fd:
                    state, latest, _ = validate(fd)
                    if direct_site(site(latest)):
                        commit_verification(latest, *(call.account or call.balance_verdict or ("unconfirmed", "temporary")))
                    prior = latest["quota_v5"]
                    q = blank_quota("unknown", "查询超时，旧余额不参与汇总。")
                    q.update(stale=True, checked_at=now(), display="余额已过期",
                             history=prior["history"], unit=prior["unit"], kind=prior["kind"],
                             expires_at=prior.get("expires_at"))
                    latest["quota_v5"] = q
                    latest["quota"] = dict(state="unknown", display=q["display"])
                    settle(state, latest)
                    transitions(before, latest, state["settings"])
                    self.save(fd, vid, state)
            raise
        finally:
            guard.cancelled.set()
            if not expired:  # otherwise the claim lapses on its own
                release()

    def batch_run(self, scheduled):
        try:
            if self.local_only:
                return
            with self.store.locked() as fd:
                vid, state = self.store.load(fd)
                upgrade(state)
                settings = state["settings"]
                if scheduled:
                    local = datetime.now()
                    if (not settings["daily_check"] or local.hour < settings["daily_hour"]
                            or state.get("daily_date", "") >= local.date().isoformat()):
                        return
                    state["daily_date"] = local.date().isoformat()
                    self.save(fd, vid, state)
                jobs = [("items", k, "check", {"what": ALL}) for k, v in state["items"].items()
                        if v["kind"] == "api_key"]
                jobs.extend(("sources", k, "sync", {}) for k, s in state["sources"].items()
                            if not self.online or s.get("enrolled_export") is True)
            for job in jobs:
                if self.stop.is_set():
                    return
                try:
                    self.remote(vid, *job, time.monotonic() + 58)
                except (HttpError, VaultError, RefreshExpired, OSError, ValueError, TypeError, OverflowError):
                    continue
            with self.store.locked() as fd:
                current, state = self.store.load(fd)
                if current == vid:
                    upgrade(state)
                    state["last_daily_run"] = now()
                    self.save(fd, vid, state)
        finally:
            self.batch.release()

    def start(self):
        # Never turn a production restart into a batch probe or source import.
        if self.online and self.balance_scheduler:
            self.start_watcher()
        if self.local_only or self.online:
            return

        def scheduler():
            while not self.stop.is_set():
                try:
                    if self.batch.acquire(False):
                        self.batch_run(True)
                except Exception:
                    pass
                self.stop.wait(60)
        threading.Thread(target=scheduler, daemon=True).start()


chat_model = conversational


def remember(state, row, point):
    # Never persist prompts, answers, response headers or raw provider errors.
    limit = min(96, max(4, 2400 // max(1, len(state["items"]))))
    row["runs"] = (row.get("runs", []) + [point])[-limit:]


class OnlineService(Service):
    """Balance watcher only. Interactive fingerprint runs are unmetered locally."""
    version = "7"
    online = True

    def interval(self, state):
        """How often a balance is read: the owner's own setting."""
        return state["settings"]["refresh_minutes"] * 60

    def due(self, row, moment, seconds):
        last = row.get("watch_at", 0)
        # A time still to come means the clock was set back since; do not wait for it to arrive again.
        return last > moment or moment - last >= seconds

    def verify_due(self, row, moment):
        """Whether the key and its list are read again: every half hour, or sooner when the App asks."""
        last = row.get("verify_at", 0)
        return (last > moment or moment - last >= VERIFY_SECONDS
                or last < self.asked and moment - last >= ASK_SECONDS)

    @staticmethod
    def held(until, moment):
        """Whether a wait is still on. One further off than a day is a clock that moved, not a real wait."""
        return moment < until <= moment + 86400

    def verify_now(self):
        self.asked = time.time()
        self.wake.set()

    def refresh_due(self):
        if not self.batch.acquire(False):
            return
        try:
            with self.store.locked() as fd:
                vid, state = self.store.load(fd)
                upgrade(state)
                duplicates = duplicate_groups(state["items"])
                moment = time.time()
                self.busy_until = {k: t for k, t in self.busy_until.items() if t > moment}
                jobs = []
                # Two clocks: the list is not held back by a balance that has to wait, nor the other way round.
                for what in ("verify", "quota"):
                    for k, r in state["items"].items():
                        try:
                            if not watching(r) or duplicates.get(k, k) != k or k in self.busy_until:
                                continue
                            if self.held(r.get("cooldown_until", 0), moment):
                                continue
                            # A vendor's balance read reads its list too: when both are due, once is enough.
                            balance_too = (direct_site(site(r)) and not self.held(r.get("retry_at", 0), moment)
                                           and self.due(r, moment, self.interval(state)))
                            if what == "verify" and self.verify_due(r, moment) and not balance_too:
                                jobs.append((k, what))
                            if what == "quota" and not self.held(r.get("retry_at", 0), moment) \
                                    and self.due(r, moment, self.interval(state)):
                                jobs.append((k, what))
                        except Exception as exc:
                            logging.warning("watcher scheduling failed: %s (%s)", what, type(exc).__name__)
            for ident, what in jobs:
                if self.stop.is_set():
                    break
                try:
                    with self.store.locked() as fd:
                        current, state = self.store.load(fd)
                        upgrade(state)
                        expected = state["items"].get(ident)
                    if current != vid or expected is None:
                        continue
                    self.remote(vid, "items", ident, "check", {"what": [what]},
                                time.monotonic() + 30, expected=expected)
                except HttpError as error:
                    if error.status == 503:
                        self.busy_until[ident] = time.time() + 30
                except Exception as exc:
                    # Never log provider data, identifiers, or exception text.
                    logging.warning("watcher item failed: %s (%s)", what, type(exc).__name__)
                    continue
        finally:
            self.batch.release()

    def start_watcher(self):
        def run():
            while not self.stop.is_set():
                try:
                    self.refresh_due()
                except Exception as exc:
                    logging.warning("watcher round failed (%s)", type(exc).__name__)
                self.wake.wait(60)
                self.wake.clear()
        threading.Thread(target=run, name="balance-watcher", daemon=True).start()


class LocalService(Service):
    """Production has no upstream, SSH reader or switch capability."""
    local_only = True

    def __init__(self, store, notifier=None):
        super().__init__(store, None, None, None, None, notifier)

    def locations(self, vid, state):
        # One separately authenticated envelope inside the encrypted vault.
        # Never stage plaintext in state["sources"], even during a save.
        if "local_locations" not in state:
            return {}
        try:
            box = b64decode(state["local_locations"], validate=True)
            data = self.store.codec("open", vid, box)
            if not data.startswith(LOCATION_TAG):
                raise VaultError("位置记录格式不符")
            rows = strict_json(data[len(LOCATION_TAG):])
            if not isinstance(rows, dict):
                raise VaultError("位置记录格式不符")
            return rows
        except (TypeError, ValueError):
            raise VaultError("位置记录格式不符") from None

    def store_locations(self, vid, state, rows):
        data = LOCATION_TAG + encoded(rows)
        box = self.store.codec("seal", vid, data)
        if len(box) < len(data) + 28:
            raise VaultError("位置记录加密失败")
        state["local_locations"] = b64encode(box).decode("ascii")

    @staticmethod
    def location_view(ident, row):
        return dict(id=ident, label=row["label"], host=row["host"], path=row["path"],
                    item_id=row["item_id"], state="never", detail="仅登记位置，不读取文件或同步。",
                    synced_at=None, changed_at=None, size=0, fingerprint="")

    def location_views(self, vid, state):
        return [self.location_view(k, v) for k, v in self.locations(vid, state).items()]

    def unlink_locations(self, vid, state, item_id):
        rows = self.locations(vid, state)
        changed = False
        for row in rows.values():
            if row["item_id"] == item_id:
                row["item_id"] = None
                changed = True
        if changed:
            self.store_locations(vid, state, rows)

    def edit_location(self, vid, state, privacy, ident, body):
        rows = self.locations(vid, state)
        if ident is not None:
            fields(body, ("confirm",), ("confirm",))
            require(ident in rows, 404)
            require(body["confirm"] == ident)
            del rows[ident]
            result = {"deleted": True}
        else:
            fields(body, ("label", "host", "path", "item_id"), ("label", "host", "path"))
            require(len(rows) < 32, 409)
            try:
                name, host = label(body["label"]), label(body["host"])
            except VaultError:
                raise HttpError(400) from None
            path = body["path"]
            require(len(host) <= 64 and isinstance(path, str) and path.isprintable()
                    and 1 <= len(path.strip()) <= 512)
            path = path.strip()
            require(all(privacy.safe(v) for v in (name, host, path)))
            item_id = body.get("item_id")
            require(item_id is None or item_id in state["items"], 404)
            require(not any((r["host"], r["path"]) == (host, path) for r in rows.values()), 409)
            ident = secrets.token_hex(16)
            rows[ident] = dict(label=name, host=host, path=path, item_id=item_id)
            result = {"source": self.location_view(ident, rows[ident])}
        self.store_locations(vid, state, rows)
        return result
