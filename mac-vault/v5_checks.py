"""Origin-bound requests and conservative quota / model evidence parsers."""
from relay_bridge import identify
TRIAL_SECONDS = 9  # the longest one stability request may stay quiet

from usable import (CAP, CAUSES, FATAL, FINISHED, PING, PUBLIC_LISTS, REQUEST_SECONDS, alive, checked_key, classify, codes, direct_site,
                    forget_unlisted, keep_trial, listed_key, tried, model_rows, model_id, read_verdict, plan as stability_plan, preferred, probe as probe_models, sentence,
                    stability_host, trial)
from urllib.parse import quote, unquote
from hashlib import sha256
import http.client
import logging
import json
import math
import re
import socket
import subprocess
import time

from vault_data import MODEL, VaultError, base_url, model_status, strict_json
from vault_upstream import BODY_MAX, DiodosHTTPS, model_result, proxy_dns_guard, remaining
from v5_state import (DOMESTIC, PERPLEXITY_PATHS, api_prefix, chat_route, official as platform_for, testable, blank_probe, blank_quota, canon, now,
                      protocol, site, stamp, relay, archive_series, obsolete)

TOKEN = "/api/usage/token/"
BILL = "/v1/dashboard/billing/subscription"
USAGE = "/v1/dashboard/billing/usage"
SUB = "/v1/usage"
DASH = "/dashboard/billing/subscription"
DASH_USAGE = "/dashboard/billing/usage"
SELF = "/api/user/self"
PATHS = {"new": TOKEN, "bill": BILL, "dashboard": DASH, "self": SELF, "sub": SUB, "deepseek": "/user/balance",
         "moon": "/v1/users/me/balance", "router": "/api/v1/key", "credits": "/api/v1/credits", "status": "/api/status"}
DENIED = "服务商没有接受这把钥匙，请检查密钥和权限。"
NETWORK = "暂时连不上服务商，请稍后再试。"


def read_stream(res, guard, anth):
    """A visible or reasoning delta proves the line. Reject truncation instead of retrying a paid POST."""
    budget = BODY_MAX
    model, finish, parts, thought, usage = "", None, [], False, {}

    def first():
        if not parts and not thought:
            guard.first_ms = round(1000 * (guard.clock() - guard.stream_started))

    while budget > 0:
        guard.check()
        raw = res.readline(budget + 1)
        budget -= len(raw)
        if not raw and finish and getattr(guard, "eof_ends", False):
            break  # this vendor ends a finished stream without a [DONE] line
        if budget < 0 or not raw:
            raise ValueError
        if not raw.startswith(b"data:"):
            continue
        data = raw[5:].strip()
        if not anth and data == b"[DONE]":
            break
        doc = strict_json(data)
        if not isinstance(doc, dict):
            raise ValueError
        base = doc.get("base_resp")
        if doc.get("error") or doc.get("type") == "error" or \
                isinstance(base, dict) and base.get("status_code") not in (0, None):
            guard.upstream = json.dumps(doc.get("error") or base or doc, ensure_ascii=False)[:600]
            raise ValueError
        kind = doc.get("type") if isinstance(doc.get("type"), str) else ""
        if kind.startswith("response."):  # the Responses API, used by some model routes
            head = doc.get("response") if isinstance(doc.get("response"), dict) else {}
            if kind in ("response.failed", "response.cancelled") or head.get("status") in ("failed", "cancelled"):
                guard.upstream = json.dumps(head.get("error") or {"code": "incomplete_" + kind},
                                            ensure_ascii=False)[:600]
                raise ValueError
        else:
            head = doc.get("message", {}) if anth else doc
        if not isinstance(head, dict):
            raise ValueError
        reported = head.get("model")
        if reported:
            if model and model != reported:
                raise ValueError
            model = reported
        for meta in (head, doc):
            counts = meta.get("usage")
            if isinstance(counts, dict):
                usage.update(counts)
        text = reasoning = ""
        if kind.startswith("response."):
            if kind == "response.output_text.delta":
                text = doc.get("delta")
            elif kind.startswith("response.reasoning"):
                reasoning = doc.get("delta")
            elif kind == "response.completed":
                finish = "stop"
                break
            elif kind == "response.incomplete":
                why = (head.get("incomplete_details") or {}).get("reason")
                finish = "length" if why == "max_output_tokens" else str(why or "incomplete")
                break
        elif anth:
            if kind == "message_stop":
                break
            delta = doc.get("delta") or {}
            if not isinstance(delta, dict):
                raise ValueError
            if delta.get("type") == "text_delta":
                text = delta.get("text")
            elif delta.get("type") == "thinking_delta":
                reasoning = delta.get("thinking")
            finish = delta.get("stop_reason") or finish
        else:
            choices = doc.get("choices") or []
            if choices:
                if not isinstance(choices, list) or not isinstance(choices[0], dict):
                    raise ValueError
                choice = choices[0]
                delta = choice.get("delta") or {}
                if not isinstance(delta, dict):
                    raise ValueError
                text = delta.get("content")
                reasoning = delta.get("reasoning_content") or delta.get("reasoning")
                finish = choice.get("finish_reason") or finish
        if isinstance(reasoning, str) and reasoning.strip():  # an empty reasoning block proves nothing
            first()
            thought = True
        if text:
            if not isinstance(text, str):
                raise ValueError
            first()
            parts.append(text)
    else:
        raise ValueError
    if not finish or not (parts or thought):
        raise ValueError
    result = dict(model=model, usage=usage, think_only=not "".join(parts).strip(), reasoned=thought)
    if anth:
        result.update(content=[dict(type="text", text="".join(parts))], stop_reason=finish)
    else:
        result.update(choices=[dict(message=dict(content="".join(parts)), finish_reason=finish)])
    return result


class HTTPS:
    def __init__(self, proxy):
        self.proxy = proxy

    def __call__(self, row, path, payload, guard):
        host = site(row)
        root = base_url("https://" + host, "")
        if canon(row["base_url"], row["provider"]) != row["base_url"]:
            raise ValueError
        prefix = api_prefix(row)
        vendor_paths = PERPLEXITY_PATHS if host == "api.perplexity.ai" else ()
        vendor = platform_for(host)
        if path in DOMESTIC_PATHS:
            if not testable(row) or path not in VENDOR_PATHS.get(vendor, ()) or payload is not None:
                raise ValueError
            if vendor == "moonshot" and (path == KIMI_PLAN) != (prefix == "/coding/v1"):
                raise ValueError
            if vendor == "glm" and (path == GLM_PLAN) != (prefix in ("/api/coding/paas/v4", "/api/anthropic/v1")):
                raise ValueError
            if path == MINI_ACCOUNT and not row["key"].startswith("sk-api-"):
                raise ValueError
            if path == MINI_PLAN and not row["key"].startswith("sk-cp-"):
                raise ValueError
        elif path in set(PATHS.values()) | {USAGE, DASH_USAGE}:
            also = vendor == "router" and path == PATHS["credits"]  # the account behind the key
            if payload is not None or vendor and PATHS.get(vendor) != path and not also:
                raise ValueError
        elif path.startswith(prefix + "/models?after_id="):
            raw = path.split("=", 1)[1]
            cursor = unquote(raw)
            if (not testable(row) or protocol(row) != "anthropic" or payload is not None or
                    not MODEL.fullmatch(cursor) or quote(cursor, safe="") != raw):
                raise ValueError
        elif path not in {prefix + "/models", prefix + "/messages", prefix + "/chat/completions", *vendor_paths}:
            raise ValueError
        headers = {"Accept": "application/json", "Connection": "close", "Host": host}
        if protocol(row) == "anthropic" and path not in DOMESTIC_PATHS | set(PATHS.values()) | {DASH_USAGE, USAGE}:
            headers["anthropic-version"] = "2023-06-01"
            if row.get("auth_style") != "relay-bearer":
                headers["x-api-key"] = row["key"]
        if "x-api-key" not in headers:
            headers["Authorization"] = "Bearer " + row["key"]
        if path == GLM_PLAN:
            headers["Authorization"] = row["key"]
        if path in DOMESTIC_PATHS:
            headers["Content-Type"] = "application/json"
        allowed = (DASH, DASH_USAGE) if row.get("balance_mode") == "dashboard" else (SELF,)
        if path in allowed and row.get("balance_token") and not vendor:
            headers["Authorization"] = "Bearer " + row["balance_token"]
            if row.get("balance_user"):
                headers["New-Api-User"] = row["balance_user"]
        data = None
        if payload is not None:
            headers["Content-Type"] = "application/json"
            if payload.get("stream"):
                headers["Accept"] = "text/event-stream, application/json"
            data = json.dumps(payload, ensure_ascii=False).encode()
        headers["User-Agent"] = "ExampleKeyVault/6"
        if path == PATHS["status"]:
            # A panel's unit settings are public. No credential goes with the request.
            headers.pop("Authorization", None)
            headers.pop("x-api-key", None)
        guard.check()
        proxy_dns_guard(host, socket.getaddrinfo)
        conn = DiodosHTTPS(host, self.proxy(), guard.deadline)
        try:
            guard.check()
            conn.connect()
            metadata = [payload["model"], (payload.get("messages") or payload["input"])[0]["content"]] if payload else []
            with guard.sending(root, path, *metadata):
                conn.sock.settimeout(remaining(guard.deadline))
                if hasattr(guard, "sent"):
                    guard.sent.add(guard.phase)
                conn.request("POST" if data else "GET", path, body=data, headers=headers)
            if data and conn.sock:
                conn.sock.settimeout(min(getattr(guard, "post_timeout", 45), max(0.1, guard.deadline - guard.clock())))
            elif conn.sock:
                conn.sock.settimeout(min(5, max(0.1, guard.deadline - guard.clock())))
            with conn.getresponse() as res:
                guard.check()
                if res.status == 429:
                    from email.utils import parsedate_to_datetime
                    retry = res.getheader("Retry-After", "")
                    try:
                        delay = int(retry) if retry.isdecimal() else int(parsedate_to_datetime(retry).timestamp() - time.time()) + 1
                        guard.retry_seconds = min(86400, max(1, delay))
                    except (TypeError, ValueError, OverflowError, AttributeError):
                        pass
                if res.status != 200 or res.getheader("Content-Encoding", "identity") != "identity":
                    if res.status >= 400 and res.getheader("Content-Encoding", "identity") == "identity":
                        # Read only to tell a dead key from a locked page; never stored.
                        try:
                            doc = strict_json(res.read(65536))
                            return res.status, doc if isinstance(doc, dict) else {}
                        except (ValueError, RecursionError):
                            pass
                    return res.status, {}
                if (payload and payload.get("stream") and
                        res.getheader("Content-Type", "").lower().startswith("text/event-stream")):
                    guard.upstream = ""
                    guard.eof_ends = host == "api.perplexity.ai"
                    try:
                        return 200, read_stream(res, guard, path.endswith("/messages"))
                    except ValueError:
                        return 200, {"stream_error": guard.upstream or "empty"}
                raw = res.read(BODY_MAX + 1)
                guard.check()
                if len(raw) > BODY_MAX:
                    return 200, {}
                try:
                    doc = strict_json(raw)
                    return 200, doc if isinstance(doc, dict) else {}
                except (ValueError, RecursionError):
                    return 200, {}
        finally:
            conn.close()


class Call:
    def __init__(self, row, send, guard):
        self.row, self.send, self.guard = row, send, guard
        self.status = []
        self.errors = []
        self.bodies = []
        self.account = None
        self.balance_verdict = None
        self.failure = ""
        self.reply = {}
        self.guard.sent = set()
        self.guard.phase = "other"
        self.limited = False
        self.problem = None
        self.prefix = api_prefix(row)

    def __call__(self, path, payload=None):
        self.guard.check()
        try:
            if not isinstance(self.send, HTTPS):
                self.guard.sent.add(self.guard.phase)
            status, doc = self.send(self.row, path, payload, self.guard)
        except (OSError, ValueError, http.client.HTTPException, VaultError, RecursionError, subprocess.SubprocessError) as error:
            status, doc = 0, {}
            self.failure = ("timeout" if isinstance(error, (socket.timeout, TimeoutError))
                            else "network" if isinstance(error, OSError) else "invalid")
        self.status.append(status)
        if payload is None and path == PATHS["router"] and site(self.row) in PUBLIC_LISTS:
            self.account = read_verdict(status, doc, self.failure, account=True)
        elif payload is None and self.guard.phase == "quota" and not self.row.get("balance_token"):
            decision = read_verdict(status, doc, self.failure)
            if decision[0] in ("dead", "paused", "limited", "arrears") and path != PATHS["status"]:
                if not self.balance_verdict or decision[0] in ("dead", "paused"):
                    self.balance_verdict = decision
        if payload is not None:
            # Keep the site's words for this one call, to say why it failed.
            self.reply = doc if isinstance(doc, dict) else {}
        if status >= 400 and isinstance(doc, dict):
            self.bodies.append(doc)
            inner = doc.get("error") if isinstance(doc.get("error"), dict) else {}
            self.errors.append(" ".join(str(d.get(k, "")) for d in (doc, inner)
                                        for k in ("code", "reason", "message", "type", "status_msg"))[:600].lower())
        if self.guard.phase == "quota" and status == 429:
            self.limited = True
        return doc if status == 200 and isinstance(doc, dict) else {}


def number(x):
    if isinstance(x, str) and re.fullmatch(r"-?[0-9]{1,18}(?:\.[0-9]{1,18})?", x):
        x = float(x)
    if type(x) in (float, int) and -10**18 < x < 10**18 and math.isfinite(x):
        return x


def business_ok(doc, call, method):
    """Reject an explicit negative acknowledgement, including a nested one."""
    if not isinstance(doc, dict) or not doc:
        return False
    for d in (doc, doc.get("data"), doc.get("quota"), doc.get("base_resp")):
        if not isinstance(d, dict):
            continue
        code = d.get("code", d.get("status_code"))
        if str(code) == "429" or str(d.get("status")) == "429":
            call.limited = True
        if (d.get("error") or any(k in d and d[k] is not True and str(d[k]).lower() not in
                ("success", "ok", "200") for k in ("success", "status", "isValid")) or
                (code is not None and not (method == "new" and code is True) and str(code) not in ("200", "0"))):
            call.problem = "接口返回业务失败，未记录余额。"
            return False
        for field in ("total_usage", "total_used", "used_quota", "used", "totalSpendAmount"):
            if field in d and d[field] is not None and (number(d[field]) is None or number(d[field]) < 0):
                call.problem = "消费值无效，未记录余额。"
                return False
    return True


def parse(method, doc, call, host):
    if not business_ok(doc, call, method):
        return
    data = doc.get("data", doc)
    if not isinstance(data, dict):
        return
    kind, unit = "balance", "USD"
    left = used = total = expiry = None
    unlimited = False
    if method == "new":
        if doc.get("code") is False or type(data.get("unlimited_quota")) is not bool:
            return
        kind, unit = "token", "站点额度"  # raw site credits are not necessarily tokens or dollars
        unlimited = data["unlimited_quota"] is True
        left, used, total = map(lambda k: number(data.get(k)), ("total_available", "total_used", "total_granted"))
        expiry = data.get("expires_at")
        user_left = number(data.get("user_quota"))
        if user_left is not None and (unlimited or left is not None and user_left < left):
            # Display the binding constraint, not an invented account spending total.
            kind, left, used, total, unlimited = "balance", user_left, None, None, False
    elif method == "self":
        # Only typed numbers from the user profile enter the vault.
        if doc.get("success") is not True or not isinstance(doc.get("data"), dict):
            return
        left, used = number(data.get("quota")), number(data.get("used_quota"))
        unit = "站点额度"
    elif method in ("bill", "dashboard"):
        total = number(data.get("hard_limit_usd"))
        if total is None or total < 0:
            return
        usage = call(USAGE if method == "bill" else DASH_USAGE)
        if not business_ok(usage, call, method):
            return
        info = usage.get("data", usage)
        cents = number(info.get("total_usage")) if isinstance(info, dict) else None
        if cents is None:
            return
        kind, used, expiry = "subscription", cents / 100, data.get("access_until")
        left = round(total - used, 9)
    elif method == "sub":
        if data.get("isValid") is False:
            return
        q = data.get("quota") or data
        if not business_ok(q, call, method):
            return
        unit = q.get("unit") or q.get("currency") or data.get("unit") or data.get("currency")
        if unit not in ("USD", "CNY", "tokens", "次", "积分"):
            unit = "站点额度"
        left = number(q.get("remaining", data.get("balance")))
        used, total = number(q.get("used")), number(q.get("limit"))
        expiry = data.get("expires_at")
        if isinstance(data.get("subscription"), dict):
            kind, expiry = "subscription", data["subscription"].get("expires_at")
            unlimited = left == -1
    elif method == "router":
        left, used, total = (number(data.get(k)) for k in ("limit_remaining", "usage", "limit"))
        unlimited = "limit" in data and data["limit"] is None and used is not None and left is None
        expiry = data.get("expires_at")
    if (used is not None and used < 0) or (total is not None and total < 0 and not unlimited):
        call.problem = "额度或消费值无效，未记录余额。"
        return
    if unlimited:
        left = total = None
    elif left is None:
        return
    if total is None and used is not None and not unlimited and kind == "token":
        total = used + left
    pct = round(100 * left / total, 2) if total and total > 0 else None
    if pct is not None and not math.isfinite(pct):
        return
    try:
        expiry = stamp(expiry) if expiry else None
    except (ValueError, OverflowError, OSError):
        expiry = None

    def show(n):
        return {"USD": "$", "CNY": "¥"}.get(unit, "") + format(n, ".8g") + (
            "" if unit in ("USD", "CNY") else unit or "站点额度")

    q = blank_quota("available", "")
    q.update(remaining=left, used=used, total=total, kind=kind, unit=unit, percent_left=pct,
             unlimited=unlimited, expires_at=expiry, display="密钥未设上限，不代表账户无限额" if unlimited
             else "欠费 " + show(-left) if left < 0
             else "剩 " + show(left) + (" / 共 " + show(total) if total is not None else ""))
    return q


# Domestic providers never join the relay fallback chain. A label is not
# authority to move a key to a different host, including a console or mirror.
GLM_ACCOUNT = "/api/biz/account/query-customer-account-report"
GLM_PACKS = "/api/biz/tokenAccounts/list/my"
GLM_PLAN = "/api/monitor/usage/quota/limit"
MINI_PLAN = "/v1/token_plan/remains"
MINI_ACCOUNT = "/account/query_balance"
KIMI_PLAN = "/coding/v1/usages"
VENDOR_PATHS = {"glm": {GLM_ACCOUNT, GLM_PACKS, GLM_PLAN}, "minimax": {MINI_PLAN, MINI_ACCOUNT},
                "deepseek": {PATHS["deepseek"]}, "moonshot": {PATHS["moon"], KIMI_PLAN}}
DOMESTIC_PATHS = set().union(*VENDOR_PATHS.values())


def unavailable(title, detail, state="unsupported"):
    q = blank_quota(state, detail)
    q["display"] = title
    return q


def reading(call, path, name):
    doc = call(path)
    status = call.status[-1]
    base = doc.get("base_resp")
    code = base.get("status_code") if isinstance(base, dict) else doc.get("code")
    denied = ("1000", "1001", "1002", "1003", "1004") if path in VENDOR_PATHS["glm"] else ("1004", "2049")
    if status in (401, 403) or str(code) in denied + ("401", "403"):
        return None, unavailable("密钥或权限有误", name + "拒绝查询，请检查密钥所属站点、套餐和读取权限。")
    if status == 429 or str(code) in ("429", "1002"):
        call.limited = True
        return None, unavailable("查询限流", name + "查询次数受限，请稍后再试。", "unknown")
    if status == 404:
        return None, unavailable("接口未开放", name + "未在当前地址开放此接口，请核对站点或套餐。")
    if status != 200:
        return None, unavailable("连接失败", name + "暂时无法返回数据，请稍后重试。", "unknown")
    allowed = ("200", "0") if path in VENDOR_PATHS["glm"] else ("0",)
    if (not business_ok(doc, call, "vendor")
            or (code is not None and str(code) not in allowed)):
        return None, incomplete(name)
    return doc, None


def incomplete(name):
    return unavailable("未返回额度", name + "未返回有效额度，请在控制台核对套餐及查询权限。", "unknown")


def moment(raw):
    # Keep a reset distinct from expiry. Only BigModel's local dates are CST.
    from datetime import datetime, timezone, timedelta
    try:
        if isinstance(raw, str) and re.fullmatch(r"[0-9]{10,13}", raw):
            raw = int(raw)
        if type(raw) is int and raw >= 10**12:
            raw //= 1000
        if isinstance(raw, str) and re.fullmatch(r"\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d", raw):
            raw = datetime.fromisoformat(raw).replace(tzinfo=timezone(timedelta(hours=8))).isoformat()
        return stamp(raw)
    except (ValueError, OverflowError, OSError):
        return None


def metric(name, unit, left, used=None, total=None, *, reset=None, expiry=None):
    if left is None:
        return None
    if unit not in ("CNY", "USD"):
        if left < 0 or (used is not None and used < 0):
            return None
        if total is not None and (total <= 0 or left > total):
            return None
        if unit in ("次", "token") and any(int(n) != n for n in (left, used, total) if n is not None):
            return None
    result = dict(name=name, unit=unit, remaining=left)
    for key, value in (("used", used), ("total", total), ("reset_at", reset), ("expires_at", expiry)):
        if value is not None:
            result[key] = value
    return result


def snapshot(name, entries, note=""):
    parts = [p for p in entries if p is not None]
    if not parts:
        return incomplete(name)
    primary = parts[0]
    unit, left, total = primary["unit"], primary["remaining"], primary.get("total")
    kind = "balance" if unit in ("CNY", "USD") else "allowance"
    value = {"CNY": "¥", "USD": "$"}.get(unit, "") + format(left, ".15g")
    q = blank_quota("available", note)
    q.update(primary)
    q.update(kind=kind, details=parts[1:9], display="剩 " + value + ("" if kind == "balance" else unit),
             percent_left=round(100 * (left / total), 6) if total else None)
    return q


def deepseek(row, call):
    doc, error = reading(call, PATHS["deepseek"], "DeepSeek")
    if error:
        return error
    values = doc.get("balance_infos")
    if not isinstance(values, list):
        return incomplete("DeepSeek")
    parts = []
    for unit in ("CNY", "USD"):
        subset = [x for x in values if isinstance(x, dict) and x.get("currency") == unit]
        if len(subset) > 1:
            return incomplete("DeepSeek")
        if not subset:
            continue
        wallet = subset[0]
        amount = number(wallet.get("total_balance"))
        if amount is None:
            continue
        parts.append(metric("账户可用", unit, amount))
        for key, label in (("topped_up_balance", "充值余额"), ("granted_balance", "有效赠金")):
            parts.append(metric(label, unit, number(wallet.get(key))))
    q = snapshot("DeepSeek", parts, "平台标记当前余额不可用于调用。" if doc.get("is_available") is False else "")
    if type(doc.get("is_available")) is bool:
        q["platform_available"] = doc["is_available"]
    return q


def moonshot(row, call):
    coding = api_prefix(row) == "/coding/v1"
    doc, error = reading(call, KIMI_PLAN if coding else PATHS["moon"], "Kimi")
    if error:
        return error
    if coding:
        entries = []
        for label, bucket in [("套餐周期", doc.get("usage"))] + [
                ("5 小时", x.get("detail")) for x in rows(doc.get("limits"))
                if x.get("window") == {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"}]:
            if not isinstance(bucket, dict):
                continue
            cap, used, left = (number(bucket.get(k)) for k in ("limit", "used", "remaining"))
            if not cap or cap < 0 or (used is None and left is None):
                continue
            if left is not None and used is not None and not math.isclose(left + used, cap):
                continue
            ratio = (left if left is not None else cap - used) / cap
            if 0 <= ratio <= 1:
                entries.append(metric(label, "%", 100 * ratio, 100 * (1 - ratio), 100,
                                      reset=moment(bucket.get("resetTime"))))
        return snapshot("Kimi Code", entries)
    data = doc.get("data")
    if not isinstance(data, dict) or number(data.get("available_balance")) is None:
        return incomplete("Kimi")
    unit = "CNY" if site(row) in ("api.moonshot.cn", "api.kimi.com") else "USD"
    return snapshot("Kimi", [metric(label, unit, number(data.get(k))) for label, k in
                             (("账户可用", "available_balance"), ("现金余额", "cash_balance"), ("代金券", "voucher_balance"))])


def rows(obj):
    return [r for r in obj[:128] if isinstance(r, dict)] if isinstance(obj, list) else []


def glm_limits(doc):
    data = doc.get("data")
    parts = []
    for item in rows(data.get("limits") if isinstance(data, dict) else None):
        kind = item.get("type")
        if kind not in ("TOKENS_LIMIT", "TIME_LIMIT", "CREDIT_LIMIT"):
            continue
        label = "工具调用" if kind == "TIME_LIMIT" else "套餐"
        if item.get("unit") == 3 and item.get("number") == 5:
            label += " · 5 小时"
        elif item.get("unit") == 6:
            label += " · 每周"
        elif item.get("unit") == 5:
            label += " · 每月"
        reset = moment(item.get("nextResetTime"))
        total, used, left, pct = (number(item.get(k)) for k in ("usage", "currentValue", "remaining", "percentage"))
        if total and total > 0 and (used is not None or left is not None):
            if left is None:
                left = total - used
            if used is None:
                used = total - left
            if math.isclose(left + used, total):
                unit = {"TOKENS_LIMIT": "token", "TIME_LIMIT": "次", "CREDIT_LIMIT": "积分"}[kind]
                parts.append(metric(label, unit, left, used, total, reset=reset))
                continue
        if pct is not None and 0 <= pct <= 100:
            parts.append(metric(label, "%", 100 - pct, pct, 100, reset=reset))
    return parts


def package_rows(doc):
    if "rows" in doc:
        return doc["rows"]
    data = doc.get("data")
    return data.get("rows", data.get("list")) if isinstance(data, dict) else data


def glm_packages(doc):
    items = package_rows(doc)
    parts = []
    for item in rows(items):
        if item.get("status") != "EFFECTIVE":
            continue
        unit = item.get("consumeType")
        if unit not in ("TOKENS", "TIMES"):
            continue
        end = moment(item.get("packageExpirationTime") or item.get("expirationTime") or item.get("expireTime"))
        if end and end <= now():
            continue
        left = number(item.get("availableBalance", item.get("remainTokenAmount", item.get("remainingToken"))))
        cap = number(item.get("tokensMagnitude", item.get("tokenBalance")))
        used = number(item.get("consumedToken"))
        if used is None and cap and left is not None and number(item.get("frozenBalance", 0)) == 0:
            used = cap - left
        pack = metric("资源包", "token" if unit == "TOKENS" else "次", left, used, cap, expiry=end)
        if pack:
            parts.append(pack)
    return sorted(parts, key=lambda p: p.get("expires_at", "~"))


def glm(row, call):
    if api_prefix(row) in ("/api/coding/paas/v4", "/api/anthropic/v1"):
        doc, error = reading(call, GLM_PLAN, "智谱套餐")
        return error or snapshot("智谱套餐", glm_limits(doc))
    doc, error = reading(call, GLM_ACCOUNT, "智谱账户")
    if error and call.status[-1] != 404:
        return error
    data = (doc or {}).get("data")
    data = data if isinstance(data, dict) else {}
    unit = "CNY" if site(row) == "open.bigmodel.cn" else "USD"
    spendable = number(data.get("availableBalance"))
    if "availableBalance" not in data and number(data.get("frozenBalance")) == 0:
        spendable = number(data.get("balance"))
    wallet = metric("账户可用", unit, spendable, number(data.get("totalSpendAmount")))
    packs, issue = reading(call, GLM_PACKS, "智谱资源包")
    extra = glm_packages(packs) if packs else []
    if not wallet and not extra:
        return issue or error or incomplete("智谱账户及资源包")
    note = "" if wallet else "未取得账户余额，仅显示生效的资源包。"
    if issue:
        note = issue["reason"]
    elif packs and not extra and package_rows(packs) != []:
        note = "未取得可识别的生效资源包，请在控制台核对。"
    elif len(extra) > 8:
        note += "仅列出最早到期的 8 个资源包。"
    return snapshot("智谱", [wallet] + extra[:8], note)


def minimax(row, call):
    key = row.get("key", "")
    if key.startswith("sk-api-"):
        doc, error = reading(call, MINI_ACCOUNT, "MiniMax 账户")
        if error:
            return error
        unit = doc.get("currency", "USD" if site(row).endswith(".minimax.io") else "CNY")
        if unit not in ("CNY", "USD") or number(doc.get("available_amount")) is None:
            return incomplete("MiniMax 账户")
        return snapshot("MiniMax", [metric(label, unit, number(doc.get(k))) for label, k in (
            ("账户可用", "available_amount"), ("现金余额", "cash_balance"), ("代金券", "voucher_balance"),
            ("信用余额", "credit_balance"), ("欠款", "owed_amount"))])
    if not key.startswith("sk-cp-"):
        return unavailable("请核对密钥类型", "MiniMax 余额需 sk-api 类型的密钥，Token Plan 用量需 sk-cp 类型。")
    doc, error = reading(call, MINI_PLAN, "MiniMax 套餐")
    if error:
        return error
    buckets = rows(doc.get("model_remains"))
    entry = next((x for x in buckets if x.get("model_name") == "general"), None)
    if not entry:
        entry = next((x for x in buckets if str(x.get("model_name")).lower().startswith("minimax-m")), {})
    parts = []
    ambiguous = []
    for key, label, end in (("current_interval_", "5 小时", "end_time"), ("current_weekly_", "每周", "weekly_end_time")):
        reset = moment(entry.get(end))
        pct = number(entry.get(key + "remaining_percent"))
        total = number(entry.get(key + "total_count"))
        # A count without a version does not establish which side of the ledger it measures.
        left = number(entry.get(key + "remaining_count"))
        count = number(entry.get(key + "usage_count"))
        if left is None and count is not None and total and total > 0 and pct is not None:
            matches = {n for n in (count, total - count) if 0 <= n <= total and
                       math.isclose(100 * n / total, pct, abs_tol=1e-8)}
            if len(matches) == 1:
                left = matches.pop()
        if left is not None and left >= 0 and int(left) == left and (total is None or total >= left and total > 0):
            if pct is not None and total and abs(pct - left / total * 100) > 1:
                ambiguous.append(label)
                continue
            parts.append(metric(label, "次", left, None if total is None else total - left, total, reset=reset))
        elif pct is not None and 0 <= pct <= 100:
            parts.append(metric(label, "%", pct, 100 - pct, 100, reset=reset))
        elif count is not None:
            ambiguous.append(label)
    reason = "、".join(ambiguous) + "：无法确认是已用还是剩余，不计入涨跌。" if ambiguous else ""
    if reason and not any(parts):
        return unavailable("次数含义待确认", reason, "unknown")
    return snapshot("MiniMax 套餐", parts, reason)


def bailian(row, call):
    host = site(row)
    plan = "Coding Plan" if host.startswith("coding.") else "Token Plan" if host.startswith("token-plan.") else None
    target = "百炼控制台的" + (plan + " 订阅页" if plan else "用量统计与免费额度页")
    return unavailable("需阿里云账号", "需阿里云账号/管理令牌及账单读取权限。普通百炼 Key 不能查云账户余额；用量见" + target + "。")


def qianfan(row, call):
    return unavailable("需百度云账单权限", "千帆模型 Key 不能查询云账户余额。需百度智能云财务权限及 AK/SK 签名，请到财务中心查看。")


def spark(row, call):
    return unavailable("需讯飞控制台授权", "星火普通推理 Key 不提供余额查询。用量和到期日见讯飞控制台的已购资源包。")


def ark(row, call):
    return unavailable("需火山云管理权限", "普通方舟 Key 不能查账。推理用量接口需火山引擎 Access Key 签名，请查看方舟用量统计。")


def hunyuan(row, call):
    return unavailable("需腾讯云账单权限", "混元模型 Key 不能查询云账户余额。需腾讯云费用中心只读权限和云 API 签名。")


ADAPTERS = {"glm": glm, "deepseek": deepseek, "moonshot": moonshot, "qwen": bailian, "minimax": minimax,
            "qianfan": qianfan, "spark": spark, "ark": ark, "hunyuan": hunyuan}


# One API family panels (one-api, new-api and forks) count in "quota" units.
UNLIMITED_HARD_LIMIT = 100_000_000  # what the billing page reports for an uncapped key


def money(amount, unit):
    sign = {"USD": "$", "CNY": "¥"}.get(unit)
    size = abs(amount)
    if sign and 0 < size < 0.01:
        return "不到 " + sign + "0.01"
    text = format(size, ".2f")
    return ("-" if amount < 0 else "") + (sign + text if sign else format(size, ".12g") + "站点额度")


def panel_units(row, call):
    """How this site prices its quota, from its public status page. Cached for a day."""
    cached = row.get("panel")
    today = now()[:10]
    if cached and cached.get("day") == today:
        return cached
    if not cached and getattr(call, "scheduled", False):
        return None  # a timer tick stays one request; a manual or import check learns the units
    limited = call.limited
    doc = call(PATHS["status"])
    call.limited = limited  # a throttled status page says nothing about the balance
    data = doc.get("data") if isinstance(doc.get("data"), dict) else {}
    per = number(data.get("quota_per_unit"))
    if not per or per <= 0:
        return cached
    shown = data.get("quota_display_type") or ("USD" if data.get("display_in_currency") else "TOKENS")
    rate = number(data.get("usd_exchange_rate")) if shown == "CNY" else 1
    if shown not in ("USD", "CNY") or not rate or rate <= 0:
        shown, rate = "站点额度", 1
    row["panel"] = dict(day=today, per=per, unit=shown, rate=rate)
    return row["panel"]


def describe(q):
    unit = q["unit"]
    if q["unlimited"]:
        q["display"] = "不限额" + ("" if q["used"] is None else " · 已用 " + money(q["used"], unit))
    else:
        left = q["remaining"]
        q["display"] = ("欠费 " + money(-left, unit) if left < 0 else "剩 " + money(left, unit))
        if q["total"] is not None:
            q["display"] += " / 共 " + money(q["total"], unit)
    return q


def in_money(row, call, q, raw):
    """Turn panel quota into money. `raw` readings are quota units; billing ones are not."""
    units = panel_units(row, call)
    if not units:
        return q
    if raw and units["unit"] in ("USD", "CNY"):
        for field in ("remaining", "used", "total"):
            if q[field] is not None:
                q[field] = round(q[field] / units["per"] * units["rate"], 6)
    elif raw:
        return q
    q["unit"] = units["unit"]
    return describe(q)


def account_behind(row, call, q):
    """An uncapped key: show the account wallet if the billing page exposes it."""
    if getattr(call, "scheduled", False) and not row.get("wallet"):
        return q
    plan = call(BILL)
    total = number(plan.get("hard_limit_usd")) if business_ok(plan, call, "bill") else None
    if total is not None and 0 <= total < UNLIMITED_HARD_LIMIT:
        usage = call(USAGE)
        cents = number(usage.get("total_usage")) if business_ok(usage, call, "bill") else None
        if cents is not None:
            own = q["used"]
            units = panel_units(row, call)
            unit = units["unit"] if units else "站点额度"
            wallet = blank_quota("available", "")
            wallet.update(kind="balance", unit=unit, total=total, used=round(cents / 100, 6),
                          remaining=round(total - cents / 100, 6), expires_at=q["expires_at"],
                          percent_left=round(100 * (total - cents / 100) / total, 2) if total else None)
            wallet["reason"] = "这是账户余额；这把 Key 本身不限额" + (
                "" if own is None else "，它已用 " + money(own, q["unit"])) + "。"
            row["wallet"] = True
            return describe(wallet)
    row.pop("wallet", None)
    q["reason"] = "这把 Key 不限额；账户余额要登录站点后台查看。"
    return q


def router_spendable(q, doc, call):
    """OpenRouter has two ceilings: the key's own limit and the account's credit. Only the tighter one can be spent."""
    data = doc.get("data") if isinstance(doc.get("data"), dict) else {}
    reply = call(PATHS["credits"])
    problem = call.problem
    accepted = business_ok(reply, call, "bill")
    call.problem = problem  # a refused credits read is reported below, not as a failure of the whole quota
    credit = reply.get("data") if accepted and isinstance(reply.get("data"), dict) else {}
    bought, spent = number(credit.get("total_credits")), number(credit.get("total_usage"))
    valid = bought is not None and spent is not None and bought >= 0 and spent >= 0
    account = round(bought - spent, 9) if valid else None
    cap = None if q["unlimited"] else q["remaining"]
    details = []
    if account is not None:
        details.append(dict(name="账户里剩的充值", unit="USD", remaining=account, used=spent, total=bought))
    if cap is not None:
        details.append(dict(name="这把 Key 的上限还剩", unit="USD", remaining=max(0, cap), total=q["total"]))
    budget = data.get("effective_budget")
    budget = number(budget.get("remaining_usd")) if isinstance(budget, dict) else None
    free = data.get("free_model_daily_requests")
    if isinstance(free, dict) and number(free.get("remaining")) is not None:
        details.append(dict(name="今天免费模型还能用", unit="次", remaining=number(free["remaining"]),
                            total=number(free.get("limit"))))
    owner = data.get("creator_user_id")
    if isinstance(owner, str) and owner:  # lets two keys of one account count its money once
        q["account"] = sha256(("openrouter:" + owner).encode()).hexdigest()[:12]
    q.update(kind="spendable", unlimited=False, total=None, percent_left=None, details=details)
    if account is None:  # not a balance: nothing is recorded as a successful reading
        q.update(state="unknown", remaining=None, display="余额没查到",
                 reason="账户里还剩多少钱这次没查到，只知道这把 Key 的上限。")
        return q
    bounds = [max(0, x) for x in (cap, budget) if x is not None]
    if account > 0 and bounds and min(bounds) < account:
        q["limited_by"], q["remaining"] = "key", min(bounds)
        if q["remaining"] == 0:
            q["reason"] = "这把 Key 的上限用完了，账户里还有钱。"
    else:  # an overdrawn account keeps its real negative figure, whatever the key allows
        q["limited_by"], q["remaining"] = "account", account
        if account < 0:
            q["reason"] = "账户欠费了。"
    return describe(q)


def panel_answer(method, doc):
    """Only one-api family replies are priced in that family's quota units."""
    data = doc.get("data") if isinstance(doc.get("data"), dict) else {}
    if method == "new":
        return data.get("object") == "token_usage"
    if method == "self":
        return doc.get("success") is True and bool(data.keys() & {"username", "role", "group"})
    return doc.get("object") == "billing_subscription"


def reading_found(row, call, q, method, doc):
    if method == "router":
        return router_spendable(q, doc, call)
    if platform_for(site(row)):
        return q
    if method != "sub" and not panel_answer(method, doc):
        return q
    if method == "new":
        q = in_money(row, call, q, True)
        return account_behind(row, call, q) if q["unlimited"] else q
    if method == "self" and q["unit"] == "站点额度":
        return in_money(row, call, q, True)
    if method in ("bill", "dashboard"):
        return in_money(row, call, q, False)
    return describe(q)


def verdict(cause, title, detail):
    q = blank_quota("unsupported", detail)
    q.update(display=title, cause=cause)
    return q


def diagnose(row, call, statuses):
    """No balance anywhere. One free model-list read says whether the key itself works."""
    start, bodies, call.failure = len(call.status), len(call.bodies), ""
    doc = call(call.prefix + "/models")
    listing = call.status[-1]
    refused = any(s in (401, 402, 403) for s in statuses)
    decision, why = judged(call, start, bodies, [doc])
    if decision in ("dead", "paused", "arrears"):
        return verdict(why, *CAUSES[why][:2])
    if decision == "limited":
        return verdict("group_revoked" if why == "group" else why, "访问受限", "请检查项目、模型或来源权限及可用额度。")
    if listing in (401, 402, 403):
        return verdict("denied", "这次没验证通过", "站点没有明确说明钥匙失效。")
    if listing == 200:
        if refused:
            return verdict("needs_login", "需管理员令牌", "Key 能用，但本站的余额接口要登录态或管理员令牌才给看。")
        return verdict("not_provided", "本站不提供余额", "Key 能用，但本站没有对 Key 开放任何余额或用量接口，请到站点后台查看。")
    if listing == 0 or listing >= 500 or listing in (408, 429):
        return blank_quota("unknown", NETWORK)
    if refused:
        return verdict("denied", "查询被拒", "站点拒绝了余额查询，无法确认是 Key 失效还是权限限制。")
    return verdict("not_provided", "本站不提供余额", "没有找到余额接口，也没法用模型列表确认 Key 状态。")


def query(row, call):
    host = site(row)
    official = platform_for(host)
    if not host:
        return blank_quota("unknown", "还没填地址")
    if official in ADAPTERS:
        if ("source" in row or "key" in row) and not testable(row):
            return unavailable("需本人确认", "仅查询本人在 App 中录入的密钥。")
        q = ADAPTERS[official](row, call)
        q["vendor"] = official
        if q["state"] == "available":
            row["quota_method"] = {"moonshot": "moon"}.get(official, official)
            if q["kind"] == "allowance":
                row["quota_method"] += ":" + q["name"] + ":" + str(q.get("expires_at") or "")
        return q
    if not official and row.get("provider") in DOMESTIC:
        return dict(unavailable("请核对官方地址", "服务商与地址不匹配，未向其他站点发送密钥。中转站请选择中转类型。"), vendor=row["provider"])
    if official and official not in PATHS:
        q = blank_quota("unsupported", "硅基流动已停用原余额接口" if official == "silicon" else
                        official + " 官方不给普通 Key 查余额，请到官方控制台查看。")
        q.update(display="官方不提供余额", cause="not_provided")
        return q
    if row.get("balance_token") and not official:
        if row.get("balance_mode") == "dashboard":
            plan = call(DASH)
            q = parse("dashboard", plan, call, host)
            if q:
                row["quota_method"] = "dashboard"
                return reading_found(row, call, q, "dashboard", plan)
            if call.status[-1] in (0, 408, 429) or call.status[-1] >= 500:
                return blank_quota("unknown", NETWORK)
            return blank_quota("unsupported", "请检查本站令牌及 Billing 读取权限。")
        profile = call(SELF)
        q = parse("self", profile, call, host)
        if q and (not row.get("balance_user") or
                  str(profile["data"].get("id")) == row["balance_user"]):
            if row.get("balance_scale"):
                for field in ("remaining", "used"):
                    if q[field] is not None:
                        q[field] = round(q[field] / row["balance_scale"], 10)
                q["unit"] = row["balance_unit"]
                q["display"] = "剩 " + str(q["remaining"]) + " " + q["unit"]
            row["quota_method"] = "self"
            return q if row.get("balance_scale") else reading_found(row, call, q, "self", profile)
        if call.status[-1] in (0, 408, 429) or call.status[-1] >= 500:
            return blank_quota("unknown", NETWORK)
        return blank_quota("unsupported", "请检查本站系统访问令牌、用户 ID 和余额读取权限。")
    chain = [official] if official else ["new", "dashboard", "bill", "sub", "self"]
    cached = row.get("quota_method")
    if cached in chain:
        chain.remove(cached)
        chain.insert(0, cached)
    if getattr(call, "scheduled", False) and not official:
        # At most one endpoint family per tick. Only billing requires a second GET.
        index = row.get("balance_route", 0) % len(chain)
        chain = [chain[index]]
    start = len(call.status)
    for method in chain:
        if call.limited or call.problem:
            break
        doc = call(PATHS[method])
        if method == "router" and getattr(call, "account", None) and call.account[0] != "ok":
            return blank_quota("unknown", "账户未确认，未记录余额。")
        if method == "dashboard" and not doc:
            if call.status[-1] in (0, 401, 403, 408, 429) or call.status[-1] >= 500:
                continue
            # Some relays only implement usage. Spending alone cannot establish a balance.
            usage = call(DASH_USAGE)
            if business_ok(usage, call, method):
                left = number(usage.get("remaining_usd"))
                if left is not None:
                    doc = {"remaining": left, "unit": "USD"}
                    q = parse("sub", doc, call, host)
                    if q:
                        row["quota_method"] = method
                        row["balance_route"] = 0
                        return reading_found(row, call, q, "sub", doc)
        q = parse(method, doc, call, host)
        if q:
            row["quota_method"] = method
            row["balance_route"] = 0
            return reading_found(row, call, q, method, doc)
    statuses = call.status[start:]
    refused = any(s in (401, 403) for s in statuses)
    if not refused and any(s == 0 or s >= 500 or s in (408, 429) for s in statuses):
        return blank_quota("unknown", NETWORK)
    if official:
        if refused:
            answer = getattr(call, "account", None) or getattr(call, "balance_verdict", None)
            if answer and answer[0] in ("dead", "paused"):
                return verdict(answer[1], *CAUSES[answer[1]][:2])
            return verdict("denied", "这次没验证通过", "余额查询被拒。")
        return blank_quota("unsupported", "这个站点没提供能识别的额度信息，请到站点后台查看。")
    if getattr(call, "scheduled", False):
        row["balance_route"] = row.get("balance_route", 0) + 1
        previous = row.get("quota_v5") or {}
        if previous.get("cause"):
            # One endpoint per tick cannot overturn a full diagnosis.
            return verdict(previous["cause"], previous["display"], previous["reason"])
    if call.limited or call.problem:
        return blank_quota("unknown", call.problem or NETWORK)
    if getattr(call, "scheduled", False):
        q = blank_quota("unsupported", "还没查明原因；手动查一次余额即可得出结论。")
        q["display"] = "还没查明"
        return q
    return diagnose(row, call, statuses)


def complete(call, model, prompt, limit, safe):
    path, style = chat_route(call.row, model)
    anth = style == "anthropic"
    arg = ("max_output_tokens" if style == "responses" else "max_completion_tokens"
           if normalized(model).startswith(("gpt-5", "o1", "o3", "o4")) and not anth else "max_tokens")
    payload = {"model": model, arg: limit,
               "input" if style == "responses" else "messages": [{"role": "user", "content": prompt}]}
    if getattr(call, "stream", False):
        payload["stream"] = True
        if style == "openai":
            payload["stream_options"] = {"include_usage": True}
        call.guard.stream_started = call.guard.clock()
    call.accepted = False
    call.failure, call.reply = "", {}
    seen = len(call.errors)
    start = time.monotonic()
    doc = call(path, payload)
    ms = round((time.monotonic() - start) * 1000)
    try:
        usage = doc.get("usage") or {}
        reasoned = doc.get("reasoned") is True

        def said(value):
            return isinstance(value, str) and bool(value.strip())
        if anth:
            text = "".join(v["text"] for v in doc["content"] if v.get("type") == "text")
            reasoned = reasoned or any(v.get("type") == "thinking" and said(v.get("thinking")) for v in doc["content"])
            finish = doc.get("stop_reason")
            n, m = usage.get("input_tokens"), usage.get("output_tokens")
        elif style == "responses" and "choices" not in doc:
            text = "".join(c.get("text", "") for o in doc["output"] for c in o.get("content") or []
                           if c.get("type") == "output_text")
            reasoned = reasoned or any(o.get("type") == "reasoning" and any(
                said(c.get("text")) for c in (o.get("summary") or []) + (o.get("content") or [])) for o in doc["output"])
            why = (doc.get("incomplete_details") or {}).get("reason")
            finish = ("stop" if doc.get("status") == "completed" else
                      "length" if doc.get("status") == "incomplete" and why == "max_output_tokens" else
                      str(why or doc.get("status") or "incomplete"))
            n, m = usage.get("input_tokens"), usage.get("output_tokens")
        else:
            choice = doc["choices"][0]
            message = choice["message"]
            text, finish = message.get("content") or "", choice.get("finish_reason")
            reasoned = reasoned or said(message.get("reasoning_content")) or said(message.get("reasoning"))
            n, m = usage.get("prompt_tokens"), usage.get("completion_tokens")
        base = doc.get("base_resp")
        if doc.get("error") or isinstance(base, dict) and base.get("status_code") not in (0, None):
            raise ValueError
        call.accepted = bool(isinstance(finish, str) and finish in FINISHED)
        report = doc.get("model", "")
        if hasattr(call, "shape") and style == "openai" and not getattr(call, "stream", False):
            # Project just the field types required by Veridrop's passive Chat validator.
            shape = {k: doc[k] for k in ("id", "object", "model") if k in doc}
            if "id" in shape:
                shape["id"] = "chatcmpl-" if str(shape["id"]).startswith("chatcmpl-") else ""
            if "object" in shape:
                shape["object"] = "chat.completion" if shape["object"] == "chat.completion" else ""
            shape["choices"] = [dict(finish_reason=finish, message=dict(role="assistant" if choice["message"].get("role") == "assistant" else ""))]
            if "usage" in doc:
                shape["usage"] = {k: usage[k] for k in ("prompt_tokens", "completion_tokens", "total_tokens")
                                  if type(usage.get(k)) is int}
            call.shape = shape
        # A line works only with an allowed ending and something actually said or thought.
        think = not text.strip() and reasoned
        if not all(isinstance(x, str) and safe(x) for x in (text, finish, report)) or not call.accepted or \
                not (text.strip() or think):
            raise ValueError
        if len(text.encode()) > 65536 or len(finish) > 60 or (report and not MODEL.fullmatch(report)):
            raise ValueError
        details = usage.get("completion_tokens_details") or usage.get("output_tokens_details") or {}
        hidden = details.get("reasoning_tokens") if isinstance(details, dict) else None
        result = dict(ok=True, reply=text if text.strip() else "（模型只返回了思考内容，线路是通的）", model_reported=report,
                      latency_ms=ms, finish=finish,
                      input_tokens=n if type(n) is int and 0 <= n < 10**9 else None,
                      output_tokens=m if type(m) is int and 0 <= m < 10**9 else None)
        if think:
            result["think_only"] = True
        if reasoned or type(hidden) is int and hidden > 0:
            result["reasoned"] = True
        return result
    except (KeyError, TypeError, ValueError, IndexError, AttributeError):
        status = call.status[-1]
        reply = call.reply
        words = " ".join(call.errors[seen:]) + " " + " ".join(
            str(reply.get(k, "")) for k in ("stream_error", "error", "base_resp", "message", "code"))
        found = codes(reply, reply.get("stream_error"))
        cause = classify(status, words, call.failure, found, document=reply)
        if cause == "too_large":
            # Remember it from whatever ordinary request met it; sizes are never probed on purpose.
            call.row["size_limit"] = dict(at=now(), model=model)
        ending = locals().get("finish")
        if status == 200 and cause in ("empty", "bad_request"):
            if ending == "content_filter":
                cause = "filtered"
            elif isinstance(ending, str) and ending not in FINISHED or "incomplete_" in words:
                cause = "incomplete"
        return dict(ok=False, latency_ms=ms, cause=cause, message=sentence(cause))


FIXED = ("Reply only with the integer: (17*9-13)/20.", "7")
ABILITY = ("How many 3-digit positive integers have distinct digits and are even? Reply with just the number.", "328")
# Events well before the respective official cutoff; no inference from a model's self-description.
CUTOFF = {
    "gpt-4o-mini": ("2023-10", "Which country won the 2022 men's FIFA World Cup? Country only.", "argentina"),
    "gpt-4.1": ("2024-06", "Which film won Best Picture at the March 2024 Oscars? Title only.", "oppenheimer"),
    "gpt-4.1-mini": ("2024-06", "Which film won Best Picture at the March 2024 Oscars? Title only.", "oppenheimer"),
    "gpt-5-mini": ("2024-05", "Which film won Best Picture at the March 2024 Oscars? Title only.", "oppenheimer"),
    "claude-haiku-4-5": ("2025-02", "Which city hosted the 2024 Summer Olympics? City only.", "paris"),
    "claude-sonnet-5-5": ("2026-06", "Who won the 2024 UEFA Euro final? Country only.", "spain"),
}
for family in ("opus", "haiku"):
    CUTOFF["claude-" + family + "-5-5"] = CUTOFF["claude-sonnet-5-5"]


def cutoff_for(model):
    name = model.lower().rsplit("/", 1)[-1]
    return CUTOFF.get(re.sub(r"-\d{4}-?\d\d-?\d\d$", "", name))


def economical(models, provider):
    # Prefer an inexpensive chat model on the selected protocol, never a tool or image model.
    def rank(name):
        value = name.lower()
        native = ("claude" in value) if provider == "anthropic" else ("gpt" in value)
        return (not native, not re.search("mini|haiku|flash|nano", value),
                not cutoff_for(name), "thinking" in value, len(name), name)
    return min(models, key=rank, default=None)


def short_verdict(answer, model, standard):
    if not answer["ok"]:
        return "insufficient", answer["message"]
    if answer.get("think_only"):
        return "insufficient", "模型只返回了思考内容，线路是通的；身份无法核验。"
    actual = answer["model_reported"].casefold()
    n, m = answer["input_tokens"], answer["output_tokens"]
    if actual and not re.fullmatch(re.escape(model.casefold()) + r"(?:-\d{4}-?\d\d-?\d\d)?", actual):
        return "suspect", "返回型号与所选型号不同，也可能是别名。"
    if not standard:
        return "insufficient", "自定义问题只测连通性；身份需固定题核验。"
    if answer["finish"] not in ("stop", "end_turn", "stop_sequence"):
        return "insufficient", "回答不完整，无法核验。"
    if answer["reply"].strip(" .。\t\r\n") != FIXED[1]:
        return "suspect", "固定算术题答案与预期的 7 不符。"
    if not actual or n is None or m is None:
        return "insufficient", "缺少型号或用量字段。"
    # Thinking is billed as output, so a model that reasoned may spend up to the cap on "7".
    if not (3 <= n <= 160 and 1 <= m <= (CAP if answer.get("reasoned") else 24)):
        return "suspect", "短题 token 计数偏离预期，可能含隐藏上下文。"
    return "match", "短题答案、回报型号与用量符合预期，不证明身份。"


def probe(row, call, model, safe):
    p = blank_probe()
    p.update(model=model or "", checked_at=now(), verdict="insufficient")
    if not row["base_url"] or not model:
        p["summary"] = "还没填地址" if not row["base_url"] else "没查到可用型号，请先指定模型。"
        return p
    cutoff = cutoff_for(model)
    questions = [("固定算术题", *FIXED), ("分档能力题", *ABILITY)]
    if cutoff:
        questions.append(("截止前知识（" + cutoff[0] + "）", *cutoff[1:]))
    samples, wrong, mismatches, missing, odd = [], 0, 0, 0, 0

    def evidence(name, result, detail):
        p["evidence"].append(dict(name=name, result=result, detail=detail))

    for index, (name, prompt, expected) in enumerate(questions):
        measured = prompt == FIXED[0] and getattr(call, "timeline", False)
        ans = complete(call, model, prompt, 24 if measured else 64, safe)
        if measured:
            # Reuse one paid fixed answer for both availability and the probe.
            call.fixed_answer = ans
        if call.status and call.status[-1] in (0, 401, 403, 429):
            evidence(name, "skip", "连接、授权或限流异常，已停止后续问题")
            for skipped, _, _ in questions[index + 1:]:
                evidence(skipped, "skip", "上一题未连通，不再发送")
            break
        if not ans["ok"] or ans["finish"] not in ("stop", "end_turn", "stop_sequence"):
            status = call.status[-1] if call.status else 0
            reason = ("未取得响应" if not status else "服务返回 HTTP %d" % status if status != 200
                      else "已达输出上限" if ans.get("finish") in ("length", "max_tokens") else "没有完整回答")
            evidence(name, "skip", reason)
            continue
        samples.append(ans)
        correct = ans["reply"].strip(" \t\r\n.。").casefold() == expected
        wrong += not correct
        evidence(name, "pass" if correct else "fail", "答案符合预期" if correct else "预期 " + expected + "，回答不同")
        report = ans["model_reported"].casefold()
        if not report:
            missing += 1
        elif not (report == model.casefold() or re.fullmatch(re.escape(model.casefold()) + r"-\d{4}-?\d\d-?\d\d", report)):
            mismatches += 1
        n, m = ans["input_tokens"], ans["output_tokens"]
        estimate = len(prompt) // 4 + 8
        if n is None or m is None:
            missing += 1
        elif not (estimate // 5 <= n <= estimate * 8 and 1 <= m <= min(64, len(ans["reply"].encode()) + 12)):
            odd += 1
    if not cutoff:
        evidence("截止前知识", "skip", "没有这个型号的官方截止日期，不计分")
    size = len(samples)
    evidence("回包结构和型号", "fail" if mismatches else "warn" if missing or size < 2 else "pass",
             "%d 个完整回包，%d 个型号不符" % (size, mismatches))
    evidence("用量与本地估算", "warn" if odd or missing or not size else "pass",
             "%d 个计数偏离估算，%d 处缺字段" % (odd, missing))
    for k in ("input_tokens", "output_tokens", "latency_ms"):
        if size and all(s[k] is not None for s in samples):
            p[k] = sum(s[k] for s in samples)
    score = max(0, 100 - 25 * wrong - 20 * mismatches - 15 * odd - 25 * (len(questions) - size) - 10 * missing)
    if size < 2 or missing or any(x["result"] == "skip" for x in p["evidence"][:2]):
        verdict, summary = "insufficient", "缺少完整答题、型号或用量信息，暂时判断不了。"
    elif mismatches >= 2 and score <= 40 and (odd or wrong):
        verdict, summary = "swapped", "多次型号不符且其他证据异常，很可能换了模型；仍需人工核对。"
    elif score < 90:
        verdict, summary = "suspect", "有回答、型号或用量不符，也可能是别名或兼容差异。"
    else:
        verdict, summary = "match", "抽查与预期相符，不能单凭答题证明模型身份。"
    p.update(score=score, verdict=verdict, summary=summary)
    return p


def normalized(model):
    return re.sub(r"-(?:latest|preview|\d{4}-?\d\d-?\d\d)$", "", model.lower().rsplit("/", 1)[-1])


def authorize_key(row, call, name, safe):
    # A list read may succeed on a read-only key. Check actual invoke permission,
    # with one tiny request, no behavioral or model comparison and no paid retry.
    name = name or preferred(row, "")
    if not name:
        listed = call(call.prefix + "/models")
        _, models = model_result(lambda *_: listed, protocol(row), safe, pages=1)
        name = economical([m for m in models if conversational(m)], protocol(row))
    if name:
        complete(call, name, "Reply 1", 8, safe)
    status = call.status[-1]
    state, reason = {
        401: ("invalid", "HTTP 401 · 服务商拒绝此钥匙"),
        403: ("denied", "HTTP 403 · 当前接口无权限"),
    }.get(status, ("unknown", "未确认调用权限 · " + ("HTTP %d" % status if status else "连接失败")))
    if name and status == 200 and getattr(call, "accepted", False):
        state, reason = "verified", "服务商接受了此模型的最小调用"
    elif not name and status == 200:
        reason = "没有可用的对话列表，请填写有权限的模型名"
    row["authorization"] = dict(model=name or "", verdict=state, summary=reason, checked_at=now())
    row["health"] = dict(state={"verified": "ok", "invalid": "error"}.get(state, "unknown"),
                         detail=reason, checked_at=now())


def conversational(name):
    return not re.search(r"audio|embedding|image|tts|whisper|moderation|realtime|video|transcri|rerank|research|dall-e|sora|imagen|veo-|music|speech", name, re.I)


def catalogue(doc):
    """Normalize both supported list shapes, without accepting a failed envelope."""
    if read_verdict(200, doc)[0] not in ("ok", "empty"):
        return {}
    return dict(doc, data=[{"id": model_id(r)} for r in model_rows(doc)])


def read_models(row, call, safe, pages=6):
    call.guard.phase = "models"
    replies = []

    def page(_, cursor):
        replies.append(call(call.prefix + "/models" + ("?after_id=" + quote(cursor, safe="") if cursor else "")))
        return catalogue(replies[-1])
    result, models = model_result(page, protocol(row), safe, pages=pages)
    if models:
        row["models"] = models if result == "available" else sorted(set(row["models"]) | set(models), key=str.casefold)[:512]
        row["models_status"] = model_status(result, now(), now())
        if result == "available":
            forget_unlisted(row)
    else:
        row["models_status"] = dict(row["models_status"], last_attempt_at=now())
    return result in ("available", "partial") and bool(models), replies


def judged(call, first_status, first_body, replies=()):
    status = call.status[-1] if len(call.status) > first_status else 0
    body = (replies[-1] if replies else {}) if status == 200 else (
        call.bodies[-1] if len(call.bodies) > first_body else {})
    return read_verdict(status, body, call.failure)


def settle(row, verdict, why):
    """One commit per verification round. Preserve prior proof and sticky refusals."""
    if verdict == "ok":
        alive(row, True)
        tried(row, "ok")
        if row["health"]["state"] == "error":
            row["health"] = dict(state="ok", detail="Key 可用", checked_at=now())
    elif verdict in ("dead", "paused", "arrears"):
        if verdict == "arrears" and (row.get("alive") or {}).get("cause") in FATAL:
            tried(row, why)
            return
        alive(row, False, why)
        tried(row, "refused")
        if verdict != "arrears":
            row["health"] = dict(state="error", detail=CAUSES[why][0], checked_at=row["alive"]["at"])
    else:
        tried(row, why)


def verify_official(row, call, safe, pages=6):
    public = site(row) in PUBLIC_LISTS
    if public:
        if call.account is None:
            call.failure = ""
            call(PATHS["router"])
        # The account result is final before touching the public catalogue.
        settle(row, *call.account)
        if call.account[0] == "ok":
            listed_key(row, 200, None, True)
        if call.limited:
            return
    elif call.limited:
        settle(row, "unconfirmed", "queued_out")
        return
    start, bodies, call.failure = len(call.status), len(call.bodies), ""
    if public:
        # An unparseable public catalogue must not discard or downgrade the private account reply.
        try:
            read_models(row, call, safe, pages)
        except (LookupError, TypeError, ValueError, OverflowError) as exc:
            row["models_status"] = dict(row["models_status"], last_attempt_at=now())
            logging.warning("public catalogue failed (%s)", type(exc).__name__)
        return
    listed, replies = read_models(row, call, safe, pages)
    decision = judged(call, start, bodies, replies)
    if decision[0] == "ok" and not listed:
        decision = "unconfirmed", "unconfirmed"
    if call.balance_verdict and decision[0] not in ("dead", "paused"):
        decision = call.balance_verdict
    settle(row, *decision)
    if decision[0] == "ok":
        checked_key(row, 200, None, False, True)
    elif decision[0] in ("dead", "paused", "arrears"):
        checked_key(row, 0, decision[1], False, False)


def verify_relay(row, call, safe):
    start, bodies, call.failure = len(call.status), len(call.bodies), ""
    listed, replies = read_models(row, call, safe, pages=1)
    verdict, why = judged(call, start, bodies, replies)
    if verdict == "ok" and not listed:
        verdict, why = "unconfirmed", "unconfirmed"
    settle(row, verdict, why)
    listed_key(row, 200 if verdict == "ok" else 0, why, verdict == "ok")


def verify_key(row, call, safe):
    if direct_site(site(row)):
        verify_official(row, call, safe, pages=1)
    else:
        verify_relay(row, call, safe)


def usability(row, call, safe):
    """Which models actually answer. Refreshes the model list first, then asks each family."""
    guard = call.guard
    if direct_site(site(row)):  # vendors are not speed tested
        return verify_official(row, call, safe)
    read_models(row, call, safe)
    guard.phase = "other"
    call.stream = True
    guard.post_timeout = REQUEST_SECONDS

    def ask(model):
        if not (MODEL.fullmatch(model) and safe(model)):
            return dict(ok=False, cause="no_model")
        guard.first_ms = None
        answer = complete(call, model, PING, CAP, safe)
        if answer["ok"]:
            answer["first_ms"] = guard.first_ms
        return answer

    record = probe_models(row, ask, guard.clock, guard.deadline)
    if record:
        if record["ok"]:
            settle(row, "ok", None)
            row["health"] = dict(state="ok", detail="实测能对话", checked_at=record["at"])
        elif record["cause"] in FATAL:
            settle(row, "dead", record["cause"])
            row["health"] = dict(state="error", detail=record["title"], checked_at=record["at"])
        else:
            row["health"] = dict(state="unknown", detail=record["title"], checked_at=record["at"])


def stability(row, call, model, safe):
    """RUNS small requests to one model, one after another. Only ever on the owner's tap."""
    guard = call.guard
    if not row["models"]:
        call.guard.phase = "models"
        result, models = model_result(lambda _, cursor: call(call.prefix + "/models"), protocol(row), safe, pages=1)
        if models:
            row["models"] = models
            row["models_status"] = model_status(result, now(), now())
    if model not in stability_plan(row) or not (MODEL.fullmatch(model) and safe(model)):
        raise ValueError
    guard.phase = "other"
    call.stream = True
    guard.post_timeout = TRIAL_SECONDS

    def ask():
        guard.first_ms = None
        answer = complete(call, model, PING, CAP, safe)
        answer.update(first_ms=guard.first_ms if answer["ok"] else None,
                      began=not answer["ok"] and guard.first_ms is not None)
        return answer

    result = trial(ask, guard.clock, guard.deadline, TRIAL_SECONDS)
    if result["sent"]:
        keep_trial(row, model, result)


def check(row, call, what, model, safe):
    at = now()
    llm = bool(row["base_url"])
    if what == ["verify"]:  # the half-hourly free read: is the key accepted, and what does the site offer
        if llm and testable(row):
            verify_key(row, call, safe)
        return
    if what == ["models"] and llm and testable(row):
        if direct_site(site(row)):
            if site(row) in PUBLIC_LISTS:
                read_models(row, call, safe)
            else:
                verify_official(row, call, safe)
        else:
            verify_relay(row, call, safe)
        return
    model_ok = False
    if "models" in what:
        call.guard.phase = "models"
        def page(_, cursor):
            suffix = "?after_id=" + quote(cursor, safe="") if cursor else ""
            return catalogue(call(call.prefix + "/models" + suffix))
        result, models = ("unsupported", []) if not llm else model_result(
            page, protocol(row), safe, pages=6 if getattr(call, "timeline", False) else 1)
        model_ok = result in ("available", "partial") and bool(models)
        prev = row["models_status"]["last_success_at"]
        if result != "unknown":
            row["models"] = models
            if result == "available":
                forget_unlisted(row)
            if "fingerprints" in row:
                row["fingerprints"] = [p for p in row["fingerprints"] if p["model"] in models]
            if "auto_models" in row:
                row["auto_models"] = [m for m in row["auto_models"] if m in models]
            prev = at if result != "unsupported" else None
        row["models_status"] = model_status(result, prev, at)
    if "quota" in what:
        call.guard.phase = "quota"
        first, first_body = len(call.status), len(call.bodies)
        q = query(row, call)
        if call.limited:
            q = unavailable("查询限流", "上游限流，冷却后可重试。", "unknown")
            row["cooldown_until"] = int(time.time()) + getattr(call.guard, "retry_seconds", 60)
        elif call.problem:
            q = unavailable("查询失败", call.problem, "unknown")
        if platform_for(site(row)) in DOMESTIC:
            q["vendor"] = platform_for(site(row))
        q["checked_at"] = at
        previous = row["quota_v5"]
        if q["state"] == "unknown" and 0 in call.status and previous["history"]:
            q.update(stale=True, display="余额已过期", reason="连接超时或失败，旧余额不参与汇总。")
        if q["state"] != "available":
            q["expires_at"] = previous.get("expires_at")
            q["kind"] = previous.get("kind")
            q["unit"] = previous.get("unit")
        history = row["quota_v5"]["history"]
        if q["state"] == "available":
            if not getattr(call, "timeline", False):
                history = [x for x in history if x["at"][:10] != at[:10]][-59:]
            else:
                previous = row["quota_v5"]
                scope = [q["unit"], q["kind"], row.get("quota_method")]
                if obsolete(row) or row.get("history_unit", [previous.get("unit"), previous.get("kind"), row.get("quota_method")]) != scope:
                    archive_series(row)
                    history = []
                row["unit_verified"] = True
                row["history_unit"] = scope
                from datetime import datetime, timedelta
                cutoff = datetime.fromisoformat(at.replace("Z", "+00:00")) - timedelta(days=7)
                history = [x for x in history if cutoff <= datetime.fromisoformat(x["at"].replace("Z", "+00:00"))
                           and x["at"] < at]
            point = dict(at=at, remaining=q["remaining"], used=q["used"])
            if q.get("reset_at"):
                point["reset_at"] = q["reset_at"]
            history.append(point)
        q["history"] = history[-340:]
        if history and not q["unit"] and row.get("history_unit"):
            q["unit"] = row["history_unit"][0]
        if not direct_site(site(row)) and not row.get("balance_token") and getattr(call, "timeline", False):
            if q.get("cause") in FATAL and call.balance_verdict and call.balance_verdict[0] in ("dead", "paused"):
                settle(row, *call.balance_verdict)
            elif q["state"] == "available" and not getattr(call, "scheduled", False) and (
                    row.get("alive") or {}).get("cause") == "key_invalid":
                settle(row, "ok", None)
        row["quota_v5"] = q
        row["quota"] = dict(state=q["state"], display=q["display"])
        if q["state"] == "available":
            row["quota"]["last_success"] = dict(at=at, display=q["display"])
    # A vendor key shows two states only, so every refresh of one also verifies it with the free list read.
    if "quota" in what and llm and testable(row) and direct_site(site(row)):
        verify_official(row, call, safe, pages=1 if getattr(call, "scheduled", False) else 6)
        call.guard.phase = "quota"

    if what in (["usable"], ["stability"]):
        if not testable(row) or getattr(call, "scheduled", False):
            raise ValueError
        if what == ["usable"]:
            usability(row, call, safe)
        else:
            stability(row, call, model, safe)
        return
    if getattr(call, "timeline", False) and set(what) & {"fingerprint", "auth", "probe"}:
        if not testable(row) or getattr(call, "scheduled", False):
            raise ValueError
        if not relay(row) and what == ["auth"]:
            authorize_key(row, call, model, safe)
        elif relay(row) and what == ["fingerprint"] and model and conversational(model):
            identify(row, call, model, safe, complete)
            if call.identity["verdict"] == "match":
                row["health"] = dict(state="ok", detail="收到完整指纹回包", checked_at=at)
        else:
            raise ValueError
        return
    if "probe" in what:
        candidates = [v for v in row["models"] if safe(v) and MODEL.fullmatch(v) and not
                      re.search(r"audio|embedding|image|tts|whisper|moderation|realtime|video|transcri", v, re.I)]
        model = model or economical(candidates, protocol(row))
        p = probe(row, call, model if llm else None, safe)
        p["history"] = (row["probe_v5"]["history"] + [dict(at=at, verdict=p["verdict"])])[-30:]
        row["probe_v5"] = p
    if not row["base_url"]:
        state, msg = "missing_url", "还没填地址"
    elif "models" in what and site(row) not in PUBLIC_LISTS and call.status and call.bodies and (
            read_verdict(call.status[0], call.bodies[0])[0] in ("dead", "paused")):
        state, msg = "error", DENIED
    elif (model_ok and site(row) not in PUBLIC_LISTS) or ("probe" in what and row["probe_v5"]["verdict"] != "insufficient"):
        state, msg = "ok", "模型列表或实测回答正常返回"
    elif not set(what) & {"models", "probe"}:
        return
    elif call.status:
        state, msg = "unknown", NETWORK
    else:
        return
    row["health"] = dict(state=state, detail=msg, checked_at=at)
