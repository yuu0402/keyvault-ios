"""合成协议和提醒的纯函数。无网络、外部适配器、真实服务或凭据。"""
import json
import re
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

DAILY_CALLS = 2
PLANS = {"strict-1": 7, "strict-2": 8}
MODELS = ("demo-enum", "demo-other", "demo-pass")
INPUT_LIMIT, OUTPUT_LIMIT = 192, 16
PROMPT = "Return the required object."
UNVERIFIED = "未验证/可疑"
CONFLICT = "重复协议矛盾（可能是路由或适配器问题）"
STATEMENT = "示例声明已验证"
ISO = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
                 r"(?:\.[0-9]{1,6})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])")


def instant(value):
    if isinstance(value, str):
        if not ISO.fullmatch(value):
            raise ValueError("invalid timestamp")
        value = datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith("Z") else value)
    if not isinstance(value, datetime) or value.utcoffset() is None:
        raise ValueError("missing timezone")
    return value.astimezone(timezone.utc)


def timestamp(value):
    if type(value) is str:
        try:
            return instant(value)
        except (ValueError, OverflowError):
            pass
    return None


def fresh(value, now):
    at = timestamp(value)
    return at is not None and timedelta(0) <= now - at < timedelta(hours=24)


def conclusion(samples):
    count = sum(row["check"] == "enum_violation" for row in samples)
    if count >= 2:
        return CONFLICT, "同一严格枚举约束两次不符，不能确认原因或品牌。"
    if count:
        return UNVERIFIED, "仅一次严格枚举约束不符。"
    return UNVERIFIED, "能力通过、自报一致和时延都不能确认身份。"


@dataclass(frozen=True)
class Probe:
    model: str
    schema: str
    prompt: str = PROMPT
    max_input_tokens: int = INPUT_LIMIT
    max_output_tokens: int = OUTPUT_LIMIT
    strict: bool = True
    retries: int = 0
    fallback: bool = False


def probe_for(model, plan):
    if model not in MODELS or plan not in PLANS:
        raise ValueError("unknown synthetic target")
    schema = json.dumps({"type": "object", "properties": {"n": {"type": "integer",
                         "enum": [PLANS[plan]]}}, "required": ["n"],
                         "additionalProperties": False}, separators=(",", ":"))
    return Probe(model, schema)


def frame_size(req):
    # Complete toy wire format. One ASCII byte = one fixture token.
    return len(("strict|%s|%d|%d|%s|%s" % (req.model, req.max_input_tokens,
                req.max_output_tokens, req.prompt, req.schema)).encode("ascii"))


class FakeTransport:
    """A finite script of in-memory replies. Never accepts a callable or URL."""
    def __init__(self, script=("violate", "violate")):
        if type(script) is not tuple or any(type(x) is not str or x not in
                ("violate", "pass", "timeout", "refuse", "oversize") for x in script):
            raise ValueError("unsupported fixture")
        self._script = script
        self.calls = []

    def _send(self, req, plan):
        if type(req) is not Probe or req != probe_for(req.model, plan) or frame_size(req) > INPUT_LIMIT:
            raise ValueError("bad fixture frame")
        index = len(self.calls)
        self.calls.append(req)
        if index >= len(self._script) or self._script[index] == "timeout":
            return None
        mode = self._script[index]
        n = PLANS[plan] if mode == "pass" else 3
        body = '{"n":%d}' % n if mode != "oversize" else "x" * 17
        if len(body.encode("ascii")) > OUTPUT_LIMIT:
            return None
        return dict(status=200, finish="refusal" if mode == "refuse" else "stop",
                    strict_accepted=True, input_tokens=frame_size(req), output_tokens=len(body),
                    latency_ms=85, reported_model=req.model, body=body)


def assess(result, probe, contract):
    evidence = {"check": "inconclusive"}
    if type(result) is not dict:
        return evidence
    latency = result.get("latency_ms")
    if type(latency) is int and 0 <= latency <= 3600000:
        evidence["weak_latency_ms"] = latency
    claim = result.get("reported_model")
    if type(claim) is str:
        evidence["weak_self_match"] = claim == probe.model
    if (result.get("error") is not None or result.get("refusal") is not None
            or result.get("finish") != "stop" or result.get("strict_accepted") is not True
            or type(result.get("status")) is not int or result["status"] != 200):
        return evidence
    body = result.get("body")
    if type(body) is not str or not body.isascii() or len(body) > OUTPUT_LIMIT:
        return evidence
    for key, expected in (("input_tokens", frame_size(probe)), ("output_tokens", len(body))):
        if type(result.get(key)) is not int or result[key] != expected:
            return evidence
        evidence[key] = expected
    match = re.fullmatch(r'[ \t\r\n]*\{[ \t\r\n]*"n"[ \t\r\n]*:[ \t\r\n]*([0-9])[ \t\r\n]*\}[ \t\r\n]*', body)
    if match:
        n = int(match[1])
        expected = json.loads(probe.schema)["properties"]["n"]["enum"][0]
        evidence.update(observed=n, expected=expected, strict_accepted=True, finish="stop",
                        status=200, check="pass" if n == expected else
                        "enum_violation" if contract else "undocumented_mismatch")
    return evidence


def balances(quota, grant, now):
    """Only exact, fresh, generation-bound synthetic V1 display values."""
    if (type(quota) is not dict or quota.get("state") != "available"
            or type(quota.get("generation")) is not int or quota["generation"] != grant.generation
            or quota.get("source") != grant.provider):
        return
    prior = quota.get("last_success")
    value = quota.get("display")
    if (type(prior) is not dict or type(value) is not str or len(value) > 96 or
            prior.get("display") != value or not fresh(prior.get("at"), now)):
        return
    at = instant(prior["at"]).isoformat()
    number = r"(0|[1-9][0-9]{0,17})"
    if grant.provider == "new-api":
        match = re.fullmatch("令牌剩余额度 " + number, value)
        if match:
            yield "new_api_quota", int(match[1]), at


def notices(grant, quota, last, now, thresholds):
    used = timestamp(last)
    created = timestamp(grant.created_at)
    if created and created > now:
        created = None
    if used and (used > now or (created and used < created)):
        used = None
    start = used or created
    rows = []
    if start and now - start >= timedelta(days=30):
        rows.append(dict(kind="idle", since=start.isoformat()))
    expiry = timestamp(grant.expires_at)
    if expiry and expiry - now <= timedelta(days=14):
        rows.append(dict(kind="expired" if expiry <= now else "expiring", at=expiry.isoformat()))
    for unit, amount, at in balances(quota, grant, now):
        limit = thresholds.get(unit)
        if type(limit) is int and 0 <= amount <= limit:
            rows.append(dict(kind="low", value=amount, unit=unit, threshold=limit,
                             observed_at=at, label="截至上次成功于 " + at))
    return dict(entry=grant.entry, last_used=used.isoformat() if used else None, reminders=rows)
