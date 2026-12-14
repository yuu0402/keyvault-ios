"""Which keys really work: remember the models that answered a tiny request, and why the rest did not."""
import json
import re
from datetime import datetime, timezone
from urllib.parse import urlsplit

CAP = 512  # a reasoning model may spend most of a small cap before its first word
LIMIT = 6  # most models one probe asks; each is asked once, so at most this many paid requests
REQUEST_SECONDS = 12  # the longest one probe request may stay quiet
PING = "Reply with just: OK"
FINISHED = ("stop", "end_turn", "length", "max_tokens", "stop_sequence")

# cause -> title, what it means, what the owner can do
CAUSES = {
    "paused": ("钥匙已暂停", "站点已暂停这把钥匙", "查看控制台"),
    "paused_resume": ("钥匙已暂停", "站点已暂停这把钥匙，可到控制台恢复", "查看控制台"),
    "revoked": ("Key 已吊销", "站点说这把 Key 已被吊销。", "换 Key"),
    "group_revoked": ("Key 分组已停用", "站点收回了这把 Key 所在分组的使用权限。", "换 Key"),
    "key_invalid": ("Key 已失效", "站点不认这把 Key。", "换 Key"),
    "arrears": ("账户欠费", "账户余额不足，站点拒绝调用。", "充值"),
    "quota_used": ("额度用完", "套餐或免费额度已经用完。", "充值或等重置"),
    "upstream_broke": ("站点上游欠费", "站点接这个模型的上游账户没钱了，不是你的余额问题。", "换模型或等站点"),
    "rate_limited": ("限流中", "站点限制了请求频率，过一会儿可以再用。", "等一等"),
    "region": ("当前地区不可用", "这个模型不对当前代理出口地区开放。", "换模型"),
    "not_open": ("模型未开通", "账户还没有开通这个模型。", "去控制台开通"),
    "no_model": ("模型不存在", "站点没有这个模型名，或这把 Key 不能用它。", "换模型"),
    "bad_request": ("站点拒绝请求", "站点不接受这次请求。", "换模型"),
    "denied": ("站点拒绝", "站点拒绝了这次调用。", "到站点后台查看"),
    "server": ("站点故障", "站点或它的上游暂时出错。", "等一等"),
    "timeout": ("超时", "等模型回应超时。", "等一等"),
    "network": ("网络不通", "Mac 经代理连不到这个站点。", "检查代理"),
    "empty": ("返回空内容", "站点返回成功但没有任何内容。", "换模型"),
    "filtered": ("内容被拦截", "站点按内容过滤中止了回答。", "换模型"),
    "incomplete": ("回答未完成", "站点返回了失败、取消或不认识的结束状态。", "换模型或稍后再试"),
    "too_large": ("请求太大", "该线路对单次请求大小有限制。", "开新会话或换线路"),
}
# When a key answers nothing, the most telling failure names the reason.
ORDER = ("paused", "paused_resume", "revoked", "group_revoked", "key_invalid", "arrears", "quota_used", "upstream_broke", "rate_limited",
         "region", "not_open", "timeout", "network", "server", "denied", "filtered", "incomplete", "bad_request",
         "too_large", "empty", "no_model")
FATAL = {"revoked", "paused", "paused_resume", "key_invalid"}
PASSING = {"rate_limited", "timeout", "network", "server", "too_large"}

# The site's own machine-readable code decides first. Keys are compared lower-cased.
CODES = {
    "api_key_revoked": "revoked", "group_not_allowed": "group_revoked",
    "invalid_api_key": "key_invalid", "api_key_disabled": "key_invalid", "api_key_expired": "key_invalid",
    "api_key_not_found": "key_invalid",
    "insufficient_quota": "arrears", "insufficient_user_quota": "arrears", "insufficient_balance": "arrears",
    "arrearage": "arrears", "accountoverdueerror": "arrears", "1113": "arrears",
    "api_key_quota_exhausted": "quota_used",
    "unsupported_country_region_territory": "region", "unsupported_country": "region",
    "rate_limit_exceeded": "rate_limited", "rate_limit_error": "rate_limited", "1302": "rate_limited",
    "1305": "rate_limited",
    "model_not_found": "no_model", "model_not_available": "no_model",
    "invalidendpointormodel.notfound": "no_model", "modelnotopen": "not_open",
    "accessdenied.unpurchased": "not_open",
    "unsupported_parameter": "bad_request", "unsupported_value": "bad_request",
    "content_filter": "filtered", "content_policy_violation": "filtered", "data_inspection_failed": "filtered",
}


def codes(*documents):
    """Machine codes from an error body: code, type, reason and vendor status codes."""
    found = []
    for doc in documents:
        if isinstance(doc, str):
            try:
                doc = json.loads(doc)
            except ValueError:
                continue
        if not isinstance(doc, dict):
            continue
        for part in (doc, doc.get("error"), doc.get("base_resp")):
            if isinstance(part, dict):
                found += [str(part[k]).lower() for k in ("code", "reason", "status_code", "type")
                          if isinstance(part.get(k), (str, int)) and not isinstance(part.get(k), bool)]
    return found


# ---------------------------------------------------------------- what one free read may conclude
from pathlib import Path

RULES = json.loads(Path(__file__).with_name("verdict_rules.json").read_text(encoding="utf8"))
MATCHES = [(r, re.compile(r["match"])) for r in RULES["rules"]]


SCOPES = [(r, re.compile(r["match"])) for r in RULES["scopes"]]
for rule, _ in SCOPES:
    CAUSES[rule["why"]] = ("访问受限", rule["title"], "检查授权范围")
ORDER += tuple(rule["why"] for rule, _ in SCOPES)


PUNCTUATION = re.compile(RULES["punctuation"])
NEUTRAL = re.compile("(?:" + "|".join(RULES["neutralTails"]) + ")")
OTHER_USE = re.compile(RULES["otherUse"])
MODEL_OBJECT = re.compile(RULES["modelObject"])
REFERENT = re.compile(RULES["referent"])
METADATA = re.compile(RULES["metadata"])
UNIVERSAL = re.compile(RULES["universal"])


def whole_key(words, predicate):
    """Account for every field, including the text before the subject."""
    def clean(fragment):
        return PUNCTUATION.sub(" ", METADATA.sub(" ", fragment)).strip()

    seen = False
    for word in words:
        if OTHER_USE.search(word):
            return False
        match = predicate.search(word)
        if match:
            # Group 1: an unmarked identifier may be a model, not a masked credential.
            if seen or match[1] or not REFERENT.fullmatch(clean(word[:match.start()])):
                return False
            seen = True
        rest = clean(word[match.end():] if match else word)
        if rest and not (not match and rest == "error") and not NEUTRAL.fullmatch(rest):
            return False
    return seen


def scoped(words, found, fatal):
    """A qualified refusal is not a verdict on the whole credential."""
    def said(key):
        return any(re.search(RULES[key], w) for w in words)

    denied = fatal or said("deny")
    for rule, pattern in SCOPES:
        if not found.isdisjoint(rule["codes"]) or denied and any(pattern.search(w) for w in words):
            if said("conflict") or any(not found.isdisjoint(r["codes"])
                    for r, _ in MATCHES if r["kind"] in ("dead", "paused")):
                return "unconfirmed", "unconfirmed"
            return "limited", rule["why"]


def evidence(document):
    words, found, bad = [], set(), False

    def visit(part, level=0):
        nonlocal bad
        if level > 12:
            bad = True
            words.append("<truncated>")
            return
        if isinstance(part, list):
            for entry in part:
                visit(entry, level + 1)
            return
        if isinstance(part, str):
            words.append(part.lower())
        if not isinstance(part, dict):
            return
        for key in RULES["fields"]:
            if isinstance(part.get(key), str):
                words.append(part[key].lower())
        for key in RULES["codes"]:
            value = part.get(key)
            if type(value) in (str, int, float):
                found.add(str(value).lower())
        for key in ("code", "status", "status_code", "error_code", *RULES["success"]):
            if key in part and part[key] is not None:
                good = RULES["good"] if key not in RULES["success"] else ("true", "ok", "success", "200")
                bad |= str(part[key]).lower() not in good
        bad |= any(str(part.get(k)).lower() in ("true", "1", "yes") for k in RULES["negative"])
        bad |= any(bool(part.get(k)) for k in ("error", "error_msg", "errors", "error_description"))
        for key in ("data", "base_resp"):
            if isinstance(part.get(key), dict):
                visit(part[key], level + 1)
        for key in RULES["fields"]:
            if isinstance(part.get(key), (dict, list)):
                visit(part[key], level + 1)
        if "errors" in part:
            visit(part["errors"], level + 1)
    visit(document)
    return words, found, bad


def model_rows(doc):
    for key in ("data", "models"):
        rows = doc.get(key)
        if isinstance(rows, list) and rows:
            return rows
    return []


def model_id(row):
    if isinstance(row, dict):
        for key in ("id", "name"):
            value = row.get(key)
            if isinstance(value, str) and value.strip():
                return value.strip()


def read_verdict(status, document, failure="", account=False):
    """Transport, structured object, scoped language, failure envelope, positive proof."""
    if failure or not status:
        return "unconfirmed", "unreachable" if failure in ("", "network", "timeout") else "unconfirmed"
    if status in (502, 503, 504):
        return "unconfirmed", "temporary"
    if status >= 500 or status == 408:
        return "unconfirmed", "site_error" if status != 408 else "temporary"
    if status == 429:
        return "unconfirmed", "queued_out"
    doc = document if isinstance(document, dict) else {}
    words, found, bad = evidence(doc)
    for structured in (True, False):
        for rule, pattern in MATCHES:
            if (not found.isdisjoint(rule["codes"]) if structured else any(pattern.search(w) for w in words)):
                why = rule["why"]
                fatal = rule["kind"] in ("dead", "paused")
                by_text = fatal and not structured
                whole = by_text and whole_key(words, pattern)
                if fatal or why in ("group", "model"):
                    restriction = scoped(words, found, fatal)
                    if restriction and not (whole and any(UNIVERSAL.search(w) for w in words)
                                            and not found):
                        return restriction
                    if by_text and not whole:
                        if any(MODEL_OBJECT.search(METADATA.sub(" ", w)) for w in words):
                            return "limited", "model"
                        return "unconfirmed", "unconfirmed"
                if why == "paused" and any(re.search(RULES["resume"], w) for w in words) and not any(
                        re.search(RULES["noResume"], w) for w in words):
                    why = "paused_resume"
                return rule["kind"], why
    restriction = scoped(words, found, False)
    if restriction:
        return restriction
    if bad or status != 200:
        return "unconfirmed", "gateway" if not doc else "unconfirmed"
    if account:
        data = doc.get("data")
        if isinstance(data, dict) and any(type(data.get(k)) in (int, float) and 0 <= data[k] < 10**18
                                         for k in RULES["account"]):
            return "ok", None
    elif any(model_id(r) for r in model_rows(doc)):
        return "ok", None
    elif not model_rows(doc) and any(doc.get(k) == [] for k in ("data", "models")):
        return "empty", "no_list"
    return "unconfirmed", "unconfirmed"


def classify(status, words="", failure="", found=(), document=None):
    """Name one failed real request. A busy or broken site is never called out of money."""
    if not failure and status not in (408, 429) and 0 < status < 500:
        # Inspect actual fields rather than the duplicated diagnostic rendering.
        doc = document if document is not None else {"message": words, "errors": [{"code": c} for c in found]}
        if document and document.get("stream_error"):
            stream = document["stream_error"]
            if isinstance(stream, str):
                try:
                    stream = json.loads(stream)
                except (ValueError, RecursionError):
                    pass
            doc = {"errors": [document, stream]}
        kind, why = read_verdict(status, doc)
        if kind == "paused":
            return why
        if kind == "dead":
            return "revoked" if "revoked" in words or "api_key_revoked" in found else why
        if kind == "limited":
            if why.startswith("scope_"):
                return why
            if why == "group":
                return "group_revoked"
            if why.startswith("quota_"):
                return "quota_used"
            if why == "source":
                return "region"
            if why == "model" and "unsupported parameter" in words.lower():
                return "bad_request"
            if why == "model" and not {"modelnotopen", "accessdenied.unpurchased"}.intersection(found):
                return "no_model"
    cause = _classify(status, words, failure, found)
    if cause in FATAL:
        return "server" if status >= 500 else "rate_limited" if status == 429 else "denied"
    if cause in ("arrears", "quota_used") and (status == 429 or status >= 500):
        return "rate_limited" if status == 429 else "server"
    return cause


def _classify(status, words="", failure="", found=()):
    """Name one failed call: transport, then the site's code, then its words, then the status."""
    words = words.lower()

    def has(*parts):
        return any(p in words for p in parts)

    if failure in ("timeout", "network"):
        return failure

    # A size refusal is about this one request, not about the key or the line holding up.
    if status == 413 or has("request entity too large", "payload too large", "request body too large",
                            "request_too_large"):
        return "too_large"
    if "1008" in found or has("(1008)") or status == 200 and has("insufficient balance", "insufficient_balance"):
        return "upstream_broke"
    for code in found:
        cause = CODES.get(code)
        # A broken gateway saying "bad key" is about its own upstream key, not this one.
        if cause and not (status >= 500 and cause in FATAL):
            return cause
    if has("not available in your region", "unsupported_country"):
        return "region"
    if status in (401, 403) and has("key has been revoked", "key revoked", "token revoked"):
        return "revoked"
    if status in (401, 403) and has("分组不再"):
        return "group_revoked"
    if has("tokens are used up", "tokens used up", "额度已用尽", "quota exceeded", "quota_exhausted", "free quota"):
        return "quota_used"
    if has("insufficient account balance", "insufficient balance", "arrearage", "credit balance is too low",
           "余额不足", "overdue"):
        return "arrears"
    if status == 429 or has("rate limit", "too many requests", "访问量过大", "overloaded"):
        return "rate_limited"
    if status >= 500:
        return "server"
    if has("has not activated"):
        return "not_open"
    if has("unsupported parameter", "unsupported value", "is not supported with this model", "unknown parameter"):
        return "bad_request"
    if has("model does not exist", "does not exist or you do not have access", "model is not supported",
           "model not found", "no available channel", "无可用渠道", "no longer available") or             has("the model") and has("does not exist", "not found"):
        return "no_model"
    if status in (401, 403) and read_verdict(status, {"message": words})[0] == "dead":
        return "key_invalid"
    if "billing_error" in found or status == 402:
        return "quota_used"
    if status in (401, 403):
        return "denied"
    if status == 404:
        return "no_model"
    if status == 0:
        return "network"
    return "empty" if status == 200 else "bad_request"


def sentence(cause):
    title, detail, _ = CAUSES[cause]
    return title + "：" + detail


# The same table as ModelFamily in the App: a family is what a model's own name starts with.
FAMILY = (("claude", ("claude",)), ("gpt", ("gpt", "chatgpt", "codex", "o1", "o3", "o4", "davinci")),
          ("gemini", ("gemini", "gemma")), ("glm", ("glm", "zhipu", "chatglm", "cogview")),
          ("deepseek", ("deepseek",)), ("qwen", ("qwen", "qwq", "qvq", "tongyi")), ("kimi", ("kimi", "moonshot")),
          ("grok", ("grok",)), ("doubao", ("doubao", "skylark")), ("minimax", ("minimax", "abab")),
          ("llama", ("llama",)), ("mistral", ("mistral", "mixtral", "codestral", "pixtral")), ("sonar", ("sonar",)))
SUFFIXES = ("free", "beta", "online", "nitro", "floor", "extended", "thinking")
CHEAP = re.compile(r"mini|flash|haiku|nano|lite|turbo|small|air", re.I)
NOT_CHAT = re.compile(r"embed|rerank|image|tts|audio|whisper|video|moderation|ocr|speech|realtime|transcri|dall|sora|"
                      r"veo|wan\d|t2[iv]|i2v|cosyvoice|paraformer|sambert|seedream|seedance|seed3d|seededit|3d-|translat|guard",
                      re.I)
# Models a vendor serves without listing them, or free ones that work on an empty wallet.
HINTS = {"open.bigmodel.cn": ("glm-4-flash", "glm-4.5-flash"),
         "dashscope.aliyuncs.com": ("qwen3.5-omni-flash", "qwen3.8-omni-flash"),
         "api.perplexity.ai": ("sonar", "sonar-pro"),
         "ark.cn-beijing.volces.com": ("doubao-seed-2-0-lite-260428",),
         "openrouter.ai": ("deepseek/deepseek-v4.1-flash-1017",),
         "api.anthropic.com": ("claude-haiku-5-5",), "api.openai.com": ("gpt-5-mini",)}
# A refused key often cannot list models; common names still draw the site's real reason.
FALLBACK = ("gpt-4o-mini", "claude-haiku-4-5", "deepseek-chat")


# The vendors' own domains. The same list as Station in the App; everything else is a private relay.
DIRECT_SITES = ("openai.com", "anthropic.com", "deepseek.com", "bigmodel.cn", "z.ai", "dashscope.aliyuncs.com",
                "dashscope-intl.aliyuncs.com", "dashscope-us.aliyuncs.com", "maas.aliyuncs.com", "volces.com",
                "volcengineapi.com", "intern-ai.org.cn", "perplexity.ai", "groq.com", "openrouter.ai",
                "generativelanguage.googleapis.com", "moonshot.cn", "moonshot.ai", "kimi.com", "kimi.ai", "minimaxi.com",
                "minimax.io", "minimax.chat", "x.ai", "mistral.ai", "siliconflow.cn", "siliconflow.com",
                "qianfan.baidubce.com", "aip.baidubce.com", "xf-yun.com", "hunyuan.cloud.tencent.com",
                "tokenhub.tencent.com", "integrate.api.nvidia.com")


def direct_site(host):
    host = host.lower()
    return any(host == d or host.endswith("." + d) for d in DIRECT_SITES)


# What a refused list read says about using the key. Outages, timeouts, queueing and gateway pages say nothing.
REFUSALS = ("arrears", "quota_used", "region")


def chatted(record):
    """Whether this record holds results of real requests; a free read never writes over those."""
    return bool(record and (record.get("sent") or record.get("models")
                            or any(f.get("name") != "models" for f in record.get("failed", []))))


PUBLIC_LISTS = ("openrouter.ai",)  # their model list answers anyone: it confirms no key


def checked_key(row, status, cause, public_list=False, listed=True):
    """An official line after one free model-list read. No model is ever asked.

    A refusal is recorded. A real model list clears an old refusal but says nothing about money, so a known
    empty wallet stays. An outage, or a 200 that is not a list, leaves what was known.
    """
    old = row.get("usable") or {}
    history = (old.get("models", []) + old.get("history", []))[:12]
    if status == 200 and public_list:
        return old or None  # this list reads without a key, so it says nothing about ours
    if chatted(old) and (cause in FATAL or cause in REFUSALS):
        return old  # kept apart: the refusal is recorded as the key's standing, not over what requests showed
    if status == 200 and listed:
        if old.get("cause") in ("arrears", "quota_used"):
            return old
        if old.get("ok"):  # a list says nothing against the models that really answered
            row["usable"] = dict(old, at=stamp(), listed=True)
        else:
            row["usable"] = dict(at=stamp(), ok=True, cause=None, title="能用", detail="", action="", models=[],
                                 history=history, failed=[], sent=0, listed=True)
    elif cause in FATAL or cause in REFUSALS:
        row["usable"] = record([], [("models", cause)], history)
        row["usable"].update(failed=[], sent=0)
    return row.get("usable")


def tried(row, result):
    """What the last free read came to, conclusive or not, so the App can say so."""
    old = row.get("last_try") or {}
    standing = row.get("alive") or {}
    proof = standing.get("at") if standing.get("ok") else old.get("proof")
    prior = old.get("misses", int(old.get("result") not in (None, "ok")))
    row["last_try"] = dict(at=stamp(), result=result, misses=0 if result == "ok" else prior + 1,
                           proof=proof, grace=result in ("temporary", "unreachable") and not prior
                           and bool(standing.get("ok")) and old.get("result") in (None, "ok"))


def alive(row, ok, cause=None):
    """When a free read last settled whether the site still takes this key. Outages settle nothing."""
    previous = row.get("alive") or {}
    if not ok and previous.get("ok"):
        row.setdefault("last_try", {})["proof"] = previous.get("at")
    row["alive"] = dict(at=stamp(), ok=ok, cause=cause)


def listed_key(row, status, cause, listed):
    """A relay after one free model-list read.

    It settles only whether the key is accepted. What real requests said is left alone: a list that comes
    back clears the refusal and nothing else, so failures stay failed and history stays history.
    """
    old = row.get("usable") or {}
    if status == 200 and listed:
        if old and not old.get("ok") and not chatted(old) and old.get("cause") in FATAL:
            row.pop("usable", None)  # an earlier version filed the refusal here


def family(name):
    parts = name.lower().rsplit("/", 1)[-1].split(":")
    while len(parts) > 1 and parts[-1] in SUFFIXES:
        parts.pop()
    leaf = parts[-1]
    for ident, prefixes in FAMILY:
        for prefix in prefixes:
            # "o1" and "o3" are whole tokens, not the start of another word.
            if leaf.startswith(prefix) and not (len(prefix) == 2 and leaf[2:3].isalpha()):
                return ident
    return "other"


def verified(row):
    record = row.get("usable") or {}
    return [m["name"] for m in record.get("models", [])]


def candidates(row, host):
    """(model, family) in the order to try: proven ones, then hints, then one family at a time."""
    listed = [m for m in row.get("models", []) if not NOT_CHAT.search(m)]
    groups = {}
    for name in sorted(listed, key=lambda m: (not CHEAP.search(m), len(m), m)):
        groups.setdefault(family(name), []).append(name)
    turns = []
    for depth in range(6):
        turns += [names[depth] for names in groups.values() if len(names) > depth]
    hints = list(HINTS.get(host, ()))
    proven = current(row, verified(row) + [m["name"] for m in (row.get("usable") or {}).get("history", [])])
    ordered = list(dict.fromkeys(proven + hints + turns)) or list(FALLBACK)
    return [(m, family(m)) for m in ordered]


def current(row, names):
    """Drop names a site no longer lists. Without a list there is nothing to drop."""
    listed = row.get("models", [])
    if not listed:
        return list(names)
    host = urlsplit(row["base_url"]).hostname or ""
    offered = set(listed) | set(HINTS.get(host, ()))
    return [n for n in names if n in offered]


def stamp():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def record(passed, failed, history=()):
    """passed: models that answered in this check. history: earlier successes not confirmed now."""
    fatal = [c for _, c in failed if c in FATAL]
    if fatal:  # a refused key overrides anything that answered before the refusal
        history, passed = list(passed) + list(history), []
    passed = sorted(passed, key=lambda m: (m.get("first_ms") is None, m.get("first_ms") or 0, m["name"]))
    cause = None
    if not passed:
        causes = [c for _, c in failed]
        cause = min(causes, key=ORDER.index) if causes else "no_model"
    title, detail, action = CAUSES[cause] if cause else ("能用", "", "")
    live = {m["name"] for m in passed}
    past = list({m["name"]: m for m in history if m["name"] not in live}.values())
    return dict(at=stamp(), ok=bool(passed), cause=cause, title=title, detail=detail, action=action,
                models=passed[:24], history=past[:12],
                failed=[dict(name=n, cause=c, title=CAUSES[c][0]) for n, c in failed[:8]])


def note(row, model, ok, first_ms=None, ms=None, cause=None):
    """Fold one manual speed test into what is already known about this key."""
    if not ok and cause == "too_large":
        return  # says how big a request may be, not whether the model works
    old = row.get("usable") or {}
    passed = [m for m in old.get("models", []) if m["name"] != model]
    history = [m for m in old.get("history", []) if m["name"] != model]
    failed = [(f["name"], f["cause"]) for f in old.get("failed", []) if f["name"] != model]
    if ok:
        passed.append(dict(name=model, first_ms=first_ms, ms=ms, at=stamp()))
        failed = [(n, c) for n, c in failed if c not in FATAL]
    else:
        cause = cause or "bad_request"
        history = [m for m in old.get("models", []) if m["name"] == model] + history
        failed.insert(0, (model, cause))
    row["usable"] = record(passed, failed, history)
    row["usable"]["sent"] = 1


def normalize(row):
    """Before v23 a success carried over from earlier was listed as working. It has no time of its own."""
    held = row.get("stability")
    if held and held.get("models"):
        held.update(summary(held["models"]))  # stored verdicts follow today's grading; nothing is re-asked
    old = row.get("usable")
    if old and not old.get("ok") and old.get("cause") == "too_large":
        # Stored before a size refusal stopped counting: it never said the line was unusable.
        if old.get("history"):
            old.update(ok=True, cause=None, title="能用", detail="", action="", failed=[])
        else:
            row["usable"] = old = None
    if not old or all(m.get("at") for m in old.get("models", [])):
        return
    carried = [m for m in old["models"] if not m.get("at")]
    old["models"] = [m for m in old["models"] if m.get("at")]
    old["history"] = (old.get("history", []) + carried)[:12]
    if not old["models"] and old.get("ok"):
        causes = [f["cause"] for f in old.get("failed", [])]
        cause = min(causes, key=ORDER.index) if causes else "no_model"
        title, detail, action = CAUSES[cause]
        old.update(ok=False, cause=cause, title=title, detail=detail, action=action)


def forget_unlisted(row):
    """After a fresh model list: a name the site dropped is history, not a working model."""
    old = row.get("usable")
    if not old or not row.get("models"):
        return
    keep = set(current(row, [m["name"] for m in old.get("models", [])]))
    gone = [m for m in old.get("models", []) if m["name"] not in keep]
    if gone:
        old["models"] = [m for m in old["models"] if m["name"] in keep]
        old["history"] = (gone + old.get("history", []))[:12]
        if not old["models"]:
            old.update(ok=False, cause="no_model", title=CAUSES["no_model"][0], detail=CAUSES["no_model"][1],
                       action=CAUSES["no_model"][2])


def preferred(row, fallback):
    names = current(row, verified(row))
    return next((n for n in names if family(n) != "other"), names[0] if names else fallback)


def probe(row, ask, clock, deadline):
    """Try models until each family has one that answers. `ask(model)` returns a complete() result.

    Each model is asked at most once, and no request starts that could not finish in time.
    """
    host = urlsplit(row["base_url"]).hostname or ""
    old = row.get("usable") or {}
    earlier = old.get("models", []) + old.get("history", [])
    known = {m["name"] for m in earlier}
    done, passed, failed, tries, fatal, oversize = {}, [], [], 0, 0, []
    for model, kind in candidates(row, host):
        if (clock() > deadline - REQUEST_SECONDS - 4 or tries >= LIMIT or fatal >= 2 and not passed
                or len(failed) >= 16 and not passed):
            break
        # Proven models are always re-checked; a family needs one answer and gets four chances.
        if model not in known and (done.get(kind, 0) >= 4 or done.get((kind, "ok"))):
            continue
        done[kind] = done.get(kind, 0) + 1
        tries += 1
        answer = ask(model)
        if answer["ok"]:
            done[(kind, "ok")] = True
            passed.append(dict(name=model, first_ms=answer.get("first_ms"), ms=answer.get("latency_ms"), at=stamp()))
        elif answer.get("cause") == "too_large":
            oversize.append(model)
        else:
            cause = answer.get("cause") or "bad_request"
            failed.append((model, cause))
            fatal += cause in FATAL
    if tries == len(oversize):
        return row.get("usable")
    passed += [m for m in old.get("models", []) if m["name"] in oversize]
    # Earlier successes that this run did not reach or could not confirm stay as history only.
    row["usable"] = record(passed, failed, earlier)
    row["usable"]["sent"] = tries
    return row["usable"]


# ---- stability: one answer proves little; ask the same model several times in a row.
RUNS = 5  # requests per model per test; a refusal that cannot change stops the model early
PLAN = 6  # most models one tap tests for one key
# The aggregator routes to third-party upstreams and drops like a relay, though it is grouped with vendors.
AGGREGATORS = ("openrouter.ai",)
# Its model list is too large to read, and these are the vendors that are region-gated behind it.
REGION_SAMPLES = ("anthropic/claude-haiku-4.5", "openai/gpt-4o-mini")
HARD = {"revoked", "group_revoked", "key_invalid", "arrears", "quota_used", "upstream_broke", "region", "not_open",
        "no_model", "bad_request", "filtered", "denied", "too_large"} | {r["why"] for r, _ in SCOPES}
GRADES = {"stable": ("稳定", 0), "mostly": ("偶尔断", 1), "blocked": ("受限", 2), "unknown": ("次数不够", 2),
          "limited": ("限流频繁", 3), "flaky": ("时通时不通", 3), "down": ("连不上", 4)}


def stability_host(host):
    return host.lower() in AGGREGATORS or not direct_site(host)


def plan(row):
    """The models one stability test would ask: what answered before, one per family, and for the
    aggregator one of each region-sensitive vendor. Empty when there is nothing worth paying for."""
    host = urlsplit(row.get("base_url") or "").hostname or ""
    old = row.get("usable") or {}
    if not host or not stability_host(host) or not old.get("ok") and old.get("cause") in FATAL | {"arrears", "quota_used"}:
        return []
    proven = current(row, [m["name"] for m in old.get("models", []) + old.get("history", [])])
    picked = []
    if host in AGGREGATORS:
        blocked = [f["name"] for f in old.get("failed", []) if f["cause"] == "region"]
        listed = row.get("models", [])
        for prefix, sample in zip(("anthropic/claude", "openai/gpt"), REGION_SAMPLES):
            name = next((n for n in blocked if n.startswith(prefix)), None) or \
                next((n for n in sorted(listed, key=lambda n: (not CHEAP.search(n), len(n), n))
                      if n.startswith(prefix) and not NOT_CHAT.search(n)), None) or (None if listed else sample)
            if name:
                picked.append(name)
    seen = {family(n) for n in picked}
    for name in proven:
        if family(name) not in seen or family(name) == "other" and len(picked) < 3:
            picked.append(name)
            seen.add(family(name))
    if not picked:
        picked = [m for m, _ in candidates(row, host)][:2] if old.get("ok") is not False else []
    return list(dict.fromkeys(picked))[:PLAN]


def grade(ok, sent, limited, stopped):
    if stopped == "too_large" or stopped and not ok:  # too large is a size limit, never a dropped line
        return "blocked"
    if sent and ok == sent and sent >= 3:
        return "stable"
    if sent < 3 and ok == sent:
        return "unknown"
    if ok * 5 >= sent * 4:  # four in five or better holds up, whatever the few misses were
        return "mostly"
    if limited >= 2 and limited * 2 >= sent - ok:
        return "limited"
    return "flaky" if ok else "down"


def trial(ask, clock, deadline, seconds):
    """Ask one model RUNS times. `ask()` returns a complete() result with first_ms and began."""
    ok, sent, breaks, limited, times, causes, stopped = 0, 0, 0, 0, [], [], ""
    while sent < RUNS and clock() < deadline - seconds - 2:
        answer = ask()
        sent += 1
        if answer["ok"]:
            ok += 1
            times.append(answer.get("first_ms") or answer.get("latency_ms") or 0)
            continue
        cause = answer.get("cause") or "bad_request"
        if cause == "too_large":  # not a try at all: it says nothing about the line holding up
            sent -= 1
            break
        causes.append(cause)
        breaks += bool(answer.get("began"))  # words started arriving, then the line dropped
        limited += cause == "rate_limited"
        if cause in HARD:
            stopped = cause
            break
    kind = grade(ok, sent, limited, stopped)
    cause = stopped or (max(set(causes), key=causes.count) if causes else None)
    title = CAUSES[cause][0] if kind == "blocked" else GRADES[kind][0]
    times.sort()
    return dict(at=stamp(), ok=ok, sent=sent, breaks=breaks, limited=limited, grade=kind, title=title,
                cause=cause,
                first_ms=times[len(times) // 2] if times else None)


def summary(models):
    """One verdict for the key from its tested models; refused models are counted apart."""
    tried = [m for m in models if m["grade"] != "blocked"]
    ok, sent = sum(m["ok"] for m in tried), sum(m["sent"] for m in tried)
    limited = sum(m["limited"] for m in tried)
    if not tried:
        kind = "blocked"
    elif all(m["grade"] == "stable" for m in tried):
        kind = "stable"
    else:
        kind = grade(ok, sent, limited, "")
        kind = "mostly" if kind == "stable" else kind
    return dict(grade=kind, title=GRADES[kind][0], rank=GRADES[kind][1], ok=ok, sent=sent,
                breaks=sum(m["breaks"] for m in tried), blocked=len(models) - len(tried),
                at=max((m["at"] for m in models), default=None))


def keep_trial(row, model, result):
    """Store one model's result and recompute the key's verdict."""
    old = [m for m in (row.get("stability") or {}).get("models", []) if m["name"] != model]
    models = [dict(result, name=model)] + old
    models = models[:PLAN * 2]
    wanted = set(plan(row)) | {model}
    models = [m for m in models if m["name"] in wanted] or models
    row["stability"] = dict(summary(models), models=sorted(
        models, key=lambda m: (GRADES[m["grade"]][1], -(m["ok"] / m["sent"] if m["sent"] else 0), m["name"])))
    return row["stability"]
