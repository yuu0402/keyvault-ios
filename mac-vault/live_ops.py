"""Fixed owner-account refresh and one explicitly requested tiny probe per key."""
from collections import Counter
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import secrets
import time

from vault import update_results
from vault_data import OFFICIAL, PublicFields, VaultError, dedup, origin
from vault_upstream import RefreshGuard, Transport, Upstream, adapter_allowed

def classifier(document, adapter, model, millis, safe):
    result = {"state": "证据不足", "why": "未取得完整、可核验的探针回包"}
    if not isinstance(document, dict):
        return result
    reported = document.get("model")
    usage = document.get("usage")
    if not isinstance(reported, str) or not safe(reported) or not isinstance(usage, dict):
        return result
    if adapter in ("new-api", "openai-relay"):
        n, m = usage.get("prompt_tokens"), usage.get("completion_tokens")
        choices = document.get("choices")
        if not isinstance(choices, list) or len(choices) != 1 or not isinstance(choices[0], dict):
            return result
        row = choices[0]
        message = row.get("message")
        text = message.get("content") if isinstance(message, dict) else None
        complete = row.get("finish_reason") == "stop"
    else:
        n, m = usage.get("input_tokens"), usage.get("output_tokens")
        parts = document.get("content")
        if not isinstance(parts, list) or len(parts) != 1 or not isinstance(parts[0], dict):
            return result
        text = parts[0].get("text") if parts[0].get("type") == "text" else None
        complete = document.get("stop_reason") in ("end_turn", "stop_sequence")
    if type(n) is not int or type(m) is not int or not (0 < n <= 256 and 0 < m <= 8):
        return result
    if not complete or not isinstance(text, str) or len(text) > 64:
        return result
    result.update(input_tokens=n, output_tokens=m, latency_ms=millis)
    if text.strip() != "7" or reported.casefold() != model.casefold():
        result.update(state="可疑", why="固定答案或回包自报型号不一致；可能是别名、路由或兼容差异")
    else:
        result.update(state="符合", why="固定答案和回包自报型号一致；不证明实际模型身份")
    return result


def add_rows(store, rows):
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        own = state["items"]
        privacy = PublicFields(own.values(), rows)
        existing = {dedup(item): item for item in own.values()}
        counts = Counter()
        for row in sorted(rows, key=lambda value: not value["base_url"]):
            if not all(privacy.safe(row[name]) for name in
                       ("id", "label", "provider", "kind", "source", "base_url")):
                counts["metadata_rejected"] += 1
                continue
            identity = dedup(row)
            if identity in existing:
                counts["duplicate"] += 1
                old = existing[identity]
                if row["kind"] == "account" and row.get("account_status") != old.get("account_status"):
                    old["account_status"] = row.get("account_status")
                    counts["account_metadata_updated"] += 1
                continue
            if row["kind"] == "api_key" and not row["base_url"] and any(
                item["key"] == row["key"] for item in own.values() if item["kind"] == "api_key"
            ):
                counts["duplicate"] += 1
                continue
            if len(own) >= 512:
                raise VaultError("条目数已达上限")
            own[row["id"]] = row
            existing[identity] = row
            counts[row["kind"]] += 1
        if counts["api_key"] or counts["account"] or counts["account_metadata_updated"]:
            store.save(fd, vault_id, state)
        return dict(counts)


def _route(row, include_configured):
    if row["kind"] != "api_key" or not row["base_url"]:
        return None
    root = origin(row["base_url"])
    adapter = row["provider"]
    if OFFICIAL.get(adapter) == root:
        return root, adapter
    # Only cards with an explicitly configured outward protocol; never guess a relay quota API.
    if include_configured and adapter == "anthropic" and row["source"].startswith(("cc-switch:", "local:")):
        return root, "anthropic-bearer-relay" if row.get("auth_style") == "relay-bearer" else "anthropic-relay"
    if include_configured and adapter == "openai" and row["source"].startswith(("cc-switch:", "local:")):
        return root, "openai-relay"
    if include_configured and adapter == "new-api":
        return root, "new-api"
    return None


def configure_outgoing(store, include_configured, selected=None):
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        privacy = PublicFields(state["items"].values())
        work = []
        for row in state["items"].values():
            if selected is not None and selected != row["id"]:
                continue
            route = _route(row, include_configured)
            if not route or not privacy.safe(route[0]) or not privacy.safe(row["id"]):
                continue
            root, adapter = route
            if not adapter_allowed(row["provider"], root, adapter):
                continue
            old = row.get("egress")
            work.append(dict(row, _saved_route=old,
                             egress=dict(origin=root, adapter=adapter, generation=secrets.token_hex(16))))
        return work


def attempt(store, row, use_probe=False, wire=None, deadline=8, clock=time.monotonic):
    wire = Transport() if wire is None else wire
    target = row["id"]
    snapshot = row["egress"]
    saved_route = row.get("_saved_route", snapshot)
    root, adapter = snapshot["origin"], snapshot["adapter"]
    with store.locked() as fd:
        vault_id, starting = store.load(fd)
    privacy = PublicFields(starting["items"].values())

    def current(fd, meta=()):
        found, state = store.load(fd)
        latest = state["items"].get(target)
        if (found != vault_id or latest is None or latest["egress"] != saved_route or
                latest["key"] != row["key"] or latest["base_url"] != row["base_url"]):
            raise VaultError("条目或外呼许可已变化")
        public = PublicFields(state["items"].values())
        if not all(public.safe(x) for x in (*meta, root, target)):
            raise VaultError("公开字段不合法")
        return state, latest, public

    @contextmanager
    def permit(meta):
        with store.locked() as fd:
            current(fd, meta)
            yield

    guard = RefreshGuard(permit, deadline, clock)
    try:
        models, quota = Upstream(wire, deadline, clock).refresh(row, guard, privacy.safe)
        with store.locked() as fd:
            guard.check()
            state, latest, public = current(fd)
            update_results(latest, models, quota, public)
            store.save(fd, vault_id, state, before_replace=guard.check)
        summary = {"models": models[0], "model_count": len(models[1]), "quota": quota["state"]}
    finally:
        guard.cancelled.set()

    if not use_probe:
        return summary
    summary.update(probe="证据不足", probe_reserved=0, probe_transport_attempt=0)
    if adapter not in {"anthropic-relay", "anthropic-bearer-relay", "openai-relay", "new-api"} or models[0] not in ("available", "partial"):
        return summary
    candidates = [value for value in models[1] if
                  value.casefold() in {"gpt-4o-mini", "gpt-4.1-nano", "glm-4-flash", "glm-4.5-flash",
                                      "glm-4.7-flash"} or
                  (value.casefold().startswith("claude-") and "haiku" in value.casefold())]
    if not candidates:
        return summary  # no known inexpensive family: don't spend an unknown price
    model = sorted(candidates, key=str.casefold)[0]
    day = datetime.now(timezone.utc).date().isoformat()
    # Inside an AES-GCM encrypted payload; never exported, printed or stored in a loose DB.
    key_slot = hashlib.sha256(("example-probe:" + row["key"]).encode("ascii")).hexdigest()
    with store.locked() as fd:
        state, latest, _ = current(fd, (model,))
        budget = state.setdefault("probe_budget", {})
        if any(k >= day for k in budget.get(key_slot, [])):
            summary["probe"] = "今日已用"
            return summary
        for slot, history in list(budget.items()):
            if all(k < day for k in history):
                del budget[slot]
        budget[key_slot] = [day]
        store.save(fd, vault_id, state)
        summary["probe_reserved"] = 1
    guard = RefreshGuard(permit, deadline, clock)
    start = clock()
    try:
        guard.check()
        # One fixed request, no retry or automatic fallback. Failures consume the reservation.
        try:
            summary["probe_transport_attempt"] = 1
            reply = wire(root, adapter, "probe", row["key"], guard, model)
            guard.check()
        except (OSError, ValueError, VaultError):
            reply = None
        observation = classifier(reply, adapter, model, max(0, round((clock()-start)*1000)), privacy.safe)
        with store.locked() as fd:
            guard.check()
            state, latest, _ = current(fd, (model,))
            latest["probe"] = dict(observation, at=datetime.now(timezone.utc).isoformat(timespec="seconds"))
            store.save(fd, vault_id, state, before_replace=guard.check)
        summary["probe"] = observation["state"]
    finally:
        guard.cancelled.set()
    return summary


def summary(store):
    with store.locked() as fd:
        _, state = store.load(fd)
    rows = tuple(state["items"].values())
    return {"total": len(rows), "kinds": dict(Counter(row["kind"] for row in rows)),
            "quota": dict(Counter(row["quota"]["state"] for row in rows if row["kind"] == "api_key")),
            "model_entries": sum(bool(row["models"]) for row in rows),
            "model_count": len({model.casefold() for row in rows for model in row["models"]}),
            "pending_address": sum(row["kind"] == "api_key" and not row["base_url"] for row in rows),
            "accounts_status": dict(Counter((row.get("account_status") or {}).get("state", "unknown")
                                             for row in rows if row["kind"] == "account")),
            "probes": dict(Counter(row["probe"]["state"] for row in rows if "probe" in row))}


def reserve_check(store, row, day):
    slot = hashlib.sha256(("example-owner-check:" + row["key"]).encode("ascii")).hexdigest()
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        current = state["items"].get(row["id"])
        if not current or current["key"] != row["key"] or current["base_url"] != row["base_url"]:
            return False
        days = state.setdefault("daily_owner_checks", {})
        if days.get(slot, "") >= day:
            return False
        for old in [k for k, v in days.items() if v < day]:
            del days[old]
        days[slot] = day
        store.save(fd, vault_id, state)
        return True
