"""Independent category expectations for the Mac, its wire view and the phone."""
import json
from pathlib import Path

ROWS = []


REASON = dict(dead="站点明确否定当前钥匙", paused="仅暂停这把钥匙，不代表永久作废", arrears="账户余额或账单被拒",
              limited="权限、来源或次数受限，不能推断钥匙失效", unconfirmed="无有效认证证据或站点异常",
              empty="合法空目录，无可确认的型号", ok="有非空字符串型号且未报错")
seen = set()


def row(group, status, body, expect):
    identity = json.dumps([status, body], sort_keys=True)
    if identity in seen:
        return
    seen.add(identity)
    ROWS.append(dict(name="%s-%03d" % (group, len(ROWS)), status=status, body=body,
                     expect=expect, reason=REASON[expect], grace=status in (0, 408, 502, 503, 504)))


# Every way a body may carry its words.
def shapes(text):
    return [{"error": {"message": text}}, {"message": text}, {"detail": text}, {"error": text}, {"msg": text},
            {"success": False, "message": text}, {"base_resp": {"status_code": 9, "status_msg": text}},
            {"errors": [{"message": text}]}, {"error_msg": text}]


DEAD = [
    "Invalid API Key", "Invalid API-key provided.", "Incorrect API key provided: sk-made-up.", "API key not valid. Please pass a valid API key.",
    "invalid x-api-key", "Invalid token", "Token has expired", "API key expired. Please renew the API key.", "This API key has been revoked",
    "API key not found", "API key has been disabled", "The API key in the request is invalid or expired",
    "无效的令牌", "令牌无效", "无效的密钥", "密钥错误", "API Key 无效", "该令牌已过期", "密钥已过期", "令牌不存在", "密钥不存在",
    "该令牌状态不可用", "API Key 已被吊销", "令牌已失效", "令牌已被禁用",
]
for i, text in enumerate(DEAD):
    for j, status in enumerate((401, 403, 400, 200)):
        options = shapes(text)
        row("dead", status, options[(i + j) % len(options)], "paused" if i in (10,24) else "unconfirmed" if i == 21 else "dead")
for body in shapes("Invalid API Key"):
    row("dead-shape", 401, body, "dead")
for code in ("invalid_api_key", "api_key_disabled", "api_key_expired", "api_key_revoked", "api_key_not_found",
             "invalid_token", "token_expired", "InvalidApiKey", "API_KEY_INVALID", "group_not_allowed"):
    for status in (401, 403, 400, 200):
        row("dead-code", status, {"error": {"code": code}}, "limited" if code == "group_not_allowed" else "paused" if code == "api_key_disabled" else "dead")
row("dead-code", 401, {"base_resp": {"status_code": 2049, "status_msg": "invalid api key"}}, "dead")

POLICY = [
    "IP not allowed", "Your IP address is not in the whitelist", "Authentication denied by IP policy", "IP 不在白名单内", "当前 IP 地址被限制访问",
    "Access denied from this country", "Country, region, or territory not supported", "该地区不支持访问", "当前区域不可用",
    "Request blocked by risk control", "请求被风控拦截", "账号触发风控，请稍后再试", "Blocked by WAF", "cloudflare challenge required",
    "Access policy denied this request", "Rate limit reached", "Too many requests", "请求过于频繁，已限流", "当前分组访问量过大",
    "Server overloaded", "系统繁忙，请稍后再试", "Service under maintenance", "系统维护中", "Service temporarily unavailable",
    "Bad gateway", "上游服务异常", "upstream error: invalid api key",
]
for i, text in enumerate(POLICY):
    for j, status in enumerate((401, 403, 400)):
        options = shapes(text)
        row("policy", status, options[(i + j) % len(options)], "limited" if i < 15 else "unconfirmed")
row("policy-code", 403, {"error": {"code": "unsupported_country_region_territory"}}, "limited")
row("policy-code", 403, {"error": {"code": "ip_not_allowed", "message": "invalid api key for this ip"}}, "limited")

# Outages, queueing and the network come before any business wording, dead or billing alike.
for status in (429, 500, 502, 503, 504, 529):
    for body in ({"error": {"code": "invalid_api_key"}}, {"message": "无效的令牌"}, {"message": "insufficient balance"},
                 {"message": "free quota exceeded"}, {"error": {"code": "insufficient_quota"}}, {}):
        row("outage", status, body, "unconfirmed")
row("network", 0, {}, "unconfirmed")

# A page, a proxy, or a refusal with no words of the site's own.
for status in (401, 403, 400, 404, 407):
    for body in ("<html><body>401 Authorization Required</body></html>", "<!DOCTYPE html><title>Just a moment...</title>",
                 "proxy authentication required", {}):
        row("page", status, body, "unconfirmed")
for status in (401, 403, 400, 404, 405, 422):
    for text in ("Unauthorized", "Forbidden", "request failed", "权限不足", "model not found", "Authentication failed", "请先登录",
                 "No permission to access this resource"):
        row("refused", status, {"error": {"message": text}}, "limited" if text in ("model not found", "No permission to access this resource") else "unconfirmed")

# The key named in the middle of the sentence, as several vendors write it.
SPLIT = ["Authentication Fails, Your api key: ****abcd is invalid (request_id: made-up)", "Your API key sk-made-up is invalid",
         "The API key (****abcd) has expired", "API key ****abcd has been revoked", "This access token ****ab12 is disabled",
         "您的 API Key：****abcd 无效", "令牌 ****abcd 已过期", "该密钥（尾号abcd）已吊销"]
for i, text in enumerate(SPLIT):
    for j, status in enumerate((401, 403, 400, 200)):
        options = shapes(text)
        row("dead-split", status, options[(i + j) % len(options)], "paused" if i == 4 else "dead")
# A bare identifier could equally be an object; keep all four original inputs.
for j, status in enumerate((401,403,400,200)):
    row("bare-identifier",status,shapes("This access token ab12 is disabled")[4+j],"unconfirmed")
# Near misses: about a model, a limit or a count, not about the key.
for text in ("max_tokens is invalid", "the token limit is invalid for this model", "token count is invalid",
             "密钥对应的模型不存在", "令牌可用渠道不存在", "api key is required", "Your api key does not have access. The model is invalid"):
    for status in (400, 403, 404):
        row("near-miss", status, {"error": {"message": text}}, "limited" if text.startswith(("密钥对应", "令牌可用", "Your api")) else "unconfirmed")

BILLING = ["Insufficient Balance", "insufficient account balance", "Your credit balance is too low", "账户余额不足", "余额不足，请充值",
           "账户已欠费", "额度已用尽", "用户额度不足"]
for i, text in enumerate(BILLING):
    for j, status in enumerate((402, 403, 400, 200)):
        options = shapes(text)
        row("billing", status, options[(i + j) % len(options)], "arrears" if i < 6 else "limited")
for code in ("insufficient_quota", "insufficient_balance", "Arrearage", "1113"):
    row("billing-code", 403, {"error": {"code": code}}, "limited" if code == "insufficient_quota" else "arrears")

listed = {"object": "list", "data": [{"id": "gpt-9"}]}
row("ok", 200, listed, "ok")
row("ok", 200, {"models": [{"name": "models/gemini-9"}]}, "ok")
for body in ({"data": []}, {}, {"object": "list"}, {"success": True, "message": ""}, "<html>ok</html>"):
    row("empty", 200, body, "empty" if body == {"data": []} else "unconfirmed")

expected = {
    "K": ["dead", "paused"] + ["dead"] * 9 + ["paused"],
    "P": ["limited"] * 12,
    "T": ["unconfirmed"] * 12,
    "B": ["arrears"] * 8 + ["limited", "arrears", "arrears", "limited"],
    "X": ["dead", "unconfirmed", "ok", "dead", "unconfirmed", "dead", "limited", "limited",
          "paused", "paused", "paused", "unconfirmed", "paused"]
}
for group, cases in json.loads(Path(__file__).with_name("review40.json").read_text()).items():
    assert len(cases) == len(expected[group])
    for i, (status, body) in enumerate(cases):
        row("review-" + group + str(i+1), status, body if isinstance(body, dict) else dict(message=body), expected[group][i])
for category, messages in {
    "limited": ["model access has been revoked", "The model for your API key is disabled", "channel not found",
                "Invalid API key for this model", "工作区权限已撤回", "账户已停用", "分组已暂停", "模型已禁用", "地区已停用", "该模型权限已撤回", "此密钥所属项目不存在",
                "模型额度已用尽", "今日次数已用完", "Your API key is invalid from this region"],
    "paused": ["密钥已经被停用", "Your access token has been suspended", "API key disabled"],
    "dead": ["密钥已删除", "令牌被撤销", "API key was revoked", "This token has been deleted"],
    "unconfirmed": ["暂停服务维护", "已被撤销", "api key provided but request format invalid", "token budget is invalid",
                    "用户状态不可用", "unknown error"]
}.items():
    for message in messages:
        row(category, 200, dict(success=False, message=message), category)
for bad in ("   ", 5, True, {}, None):
    row("type", 200, {"data":[{"id":bad}]}, "unconfirmed")
for bad in (dict(success=False), dict(ok=False), dict(failure=True), dict(failed=True), dict(authenticated=False), dict(error="error"), dict(errors=["failure"]), dict(code=999)):
    row("conflict", 200, dict(listed, **bad), "unconfirmed")
row("mixed", 200, {"errors":[1, "API key expired", {"message":"other"}]}, "unconfirmed")
row("mixed", 200, {"data":[None, {"id":5}, {"name":"gpt-5"}]}, "ok")

# Scope is the object of the denial, not just another synonym for a bad key.
def boundary(name, status, body, category, why=None, call=None):
    if isinstance(body, str):
        body = {"message": body}
    n = len(ROWS)
    row(name, status, body, category)
    target = ROWS[-1] if len(ROWS) > n else next(r for r in ROWS if r["status"] == status and r["body"] == body)
    assert target["expect"] == category
    if why:
        target["why"] = why
    if call:
        target["call"] = call


for why, cases in {
    "scope_catalog": [("Z3", "API key is disabled for the models endpoint only"),
                      ("Z4", "API key is disabled for listing models"),
                      ("catalog", "这把钥匙仅在列出模型时被禁用"), ("catalog-path", "Token disabled for GET /v1/models")],
    "scope_image": [("P2", "该密钥已禁用图像生成功能"), ("Y8", "Your API key has been disabled for the images endpoint"),
                    ("image", "Token revoked for image generation only"), ("image-zh", "此令牌无权生成图片")],
    "scope_operation": [("Z5", "API key is invalid for the requested operation, but valid for chat."),
                        ("Z5-full", "This API key is invalid for the requested operation, but valid for chat."),
                        ("P3", "The API key is invalid for the requested resource"),
                        ("operation", "令牌对该操作无效"), ("operation-zh", "无效的密钥，仅限当前操作")],
    "scope_endpoint": [("Z1", "Your API key is disabled for this endpoint only. Other endpoints are available."),
                       ("Z6", "Token expired for this endpoint only"), ("Z7", "Your API key is disabled for this API only"),
                       ("Z8", "API key is valid, but disabled for this endpoint"),
                       ("P1", "Your API key is disabled for this endpoint"), ("endpoint", "密钥已停用此接口"),
                       ("path", "Token suspended on /v1/audio"), ("endpoint-zh", "当前接口不允许使用此令牌")],
    "scope_permission": [("Y6", "Token invalid for this operation: missing permissions"),
                         ("Z2", "This token is invalid for the requested scope"),
                         ("P7", "Access token invalid for scope billing.read"),
                         ("permission", "该密钥已禁用写入权限"), ("scope", "令牌无效：缺少授权范围")],
    "scope_feature": [("feature", "The token is disabled for file uploads"), ("feature-zh", "此令牌已停用语音转写功能"),
                      ("chat", "Access token is invalid for chat"), ("search", "该密钥已禁用搜索")],
}.items():
    for name, message in cases:
        boundary(name, 403, message, "limited", why, why)
for code, why in [("insufficient_scope","scope_permission"), ("endpoint_disabled","scope_endpoint"),
                  ("feature_disabled","scope_feature"), ("operation_not_permitted","scope_operation"),
                  ("list_models_forbidden","scope_catalog"), ("image_generation_disabled","scope_image")]:
    boundary("scope-code", 403, {"code": code}, "limited", why, why)
for name, text, kind in [("Z4-whole","API key is disabled","paused"), ("Z5-whole","API key is invalid","dead"),
                         ("Y6-whole","Token invalid","dead"), ("P2-whole","该密钥已禁用","paused"),
                         ("D3","凭据已失效，请重新创建","dead"), ("whole","This API key has been revoked","dead")]:
    why = "paused" if kind == "paused" else "key_invalid"
    boundary(name, 403, text, kind, why, "revoked" if "revoked" in text else why)
for name, text, resume in [
    ("S9", "这把 key 已暂停，无法在控制台恢复", False),
    ("Y9", "此 key 已暂停，仅管理员可恢复，无法自行恢复", False),
    ("admin", "密钥已暂停，仅管理员可以在控制台恢复", False),
    ("negative", "密钥已停用，你不可以在控制台恢复", False),
    ("negative-en", "Token disabled; you cannot resume it in the dashboard", False),
    ("admin-en", "Key suspended; only an administrator can resume it in the console", False),
    ("passive", "Key disabled; it may be reactivated", False),
    ("S6", "密钥状态为停用，请在控制台恢复", True),
    ("self", "密钥已暂停，您可以自行到控制台恢复", True),
    ("self-en", "Key suspended; you can resume it in the dashboard", True)]:
    why = "paused_resume" if resume else "paused"
    boundary(name, 403, text, "paused", why, why)
for body in [{"code":"api_key_disabled","message":"Key disabled for this endpoint"},
             {"errors":[{"message":"API key revoked"},{"message":"endpoint disabled"}]},
             {"message":"Token disabled globally but disabled only for this operation"},
             {"message":"API key suspended for an unspecified target"},
             {"message":"Invalid API key for a custom target"},
             {"message":"Token invalid but still valid"},
             {"message":"密钥已禁用某项未知能力"}]:
    boundary("unclear",403,body,"unconfirmed","unconfirmed","denied")
boundary("Y10",403,"The token has been revoked for this channel only","limited","model","no_model")
boundary("P4",403,"API key revoked for access to this model","limited","model","no_model")
boundary("success-detail",200,dict(listed,message="Available endpoints and permissions"),"ok")

# Exercise the real-call fallback independently of free reads, without sending a call.
for kind, cause, keys in [
    ("dead", "revoked", "api_key_revoked"), ("limited","group_revoked","group_not_allowed"),
    ("dead","key_invalid","invalid_api_key api_key_expired api_key_not_found"), ("paused","paused","api_key_disabled"),
    ("limited","quota_used","insufficient_quota insufficient_user_quota api_key_quota_exhausted"),
    ("arrears","arrears","insufficient_balance arrearage accountoverdueerror 1113"),
    ("limited","region","unsupported_country_region_territory unsupported_country"),
    ("unconfirmed","rate_limited","rate_limit_exceeded rate_limit_error 1302 1305"),
    ("limited","no_model","model_not_found model_not_available"),
    ("unconfirmed","no_model","invalidendpointormodel.notfound"),
    ("unconfirmed","not_open","modelnotopen accessdenied.unpurchased"),
    ("unconfirmed","bad_request","unsupported_parameter unsupported_value"),
    ("unconfirmed","filtered","content_filter content_policy_violation data_inspection_failed")]:
    for code in keys.split():
        boundary("call-code",403,{"code":code},kind,call=cause)
for status, message, kind, cause in [
    (413,"request entity too large","unconfirmed","too_large"),
    (400,"payload too large","unconfirmed","too_large"),
    (400,"upstream (1008)","unconfirmed","upstream_broke"),
    (200,"insufficient balance","arrears","upstream_broke"),
    (403,"tokens used up","unconfirmed","quota_used"),
    (403,"free quota","unconfirmed","quota_used"),
    (403,"分组不再支持","limited","group_revoked"),
    (403,"account has not activated","unconfirmed","not_open"),
    (400,"unsupported parameter","unconfirmed","bad_request"),
    (400,"unknown parameter","unconfirmed","bad_request"),
    (404,"no available channel","unconfirmed","no_model"),
    (403,"no longer available","unconfirmed","no_model"),
    (403,"key revoked for the requested operation","limited","scope_operation"),
    (403,"invalid token count","unconfirmed","denied"),
    (429,"API key revoked","unconfirmed","rate_limited"),
    (503,"insufficient balance","unconfirmed","server"),
    (401,"unauthorized","unconfirmed","denied")]:
    boundary("call-phrase",status,message,kind,call=cause)

# Review fixtures are independent of the production matcher. Preserve the five
# headline examples, the full 12 mixed inputs and neutral/universal controls.
review = json.loads(Path(__file__).with_name("review42.json").read_text())
for group, reasons in {
    "mixed": "model feature endpoint model feature model permission endpoint feature permission permission model",
    "pair": "feature feature feature model paused permission permission"
}.items():
    assert len(review[group]) == len(reasons.split())
    for i, (text, reason) in enumerate(zip(review[group], reasons.split()), 1):
        why = reason if reason in ("model", "paused") else "scope_" + reason
        boundary("review42-%s%d" % (group,i), 403, text, "paused" if why == "paused" else "limited",
                 why, "no_model" if why == "model" else why)
for i, text in enumerate(review["Q"], 1):
    # No definite object or no explicit denial in these four; never a key refusal.
    boundary("review42-Q%d" % i, 403, text, "unconfirmed" if i in (9,10,26,27) else "limited")
for group in ("D","S","N"):
    for i, text in enumerate(review[group], 1):
        why = ("key_invalid" if group == "D" else
               "paused_resume" if group == "S" and i in (2,8,9,12,13) else "paused")
        boundary("review42-%s%d" % (group,i), 403, text, "dead" if group=="D" else "paused", why)
for text in ("该令牌已停用　不明项", "API key suspended: arbitrary_object", "For custom use, token invalid",
             "仅供测试，该密钥已禁用", "其他用途正常。此密钥已失效"):
    boundary("unknown-tail",403,text,"unconfirmed","unconfirmed")
boundary("other-field",403,{"message":"API key is disabled","detail":"Other uses still work; read-only"},"limited","scope_permission")
boundary("structured",403,{"code":"invalid_api_key","message":"Authentication failed."},"dead","key_invalid")
boundary("structured",403,{"code":"api_key_paused","detail":"Contact the provider."},"paused","paused")

# v43: the whole reply is evidence, not just the predicate's suffix.
for name, body, scope in [
    ("C12", "此令牌可用于查询。执行写入时，令牌无效。", "write"),
    ("P02", "执行写入时，令牌无效。此令牌可用于查询。", "write"),
    ("P05", "This token works with GET. On POST the token is invalid.", "post"),
    ("P08", {"error":{"message":"此令牌可用于查询。\n执行写入时，令牌无效。"}}, "write"),
    ("C05", "通用对话正常。访问音频时该密钥已停用。", "audio"),
    ("query","执行查询时，令牌无效","query"),
    ("prefix", "On POST the token is invalid", "post"),
    ("nested", {"message":{"message":"Your token is invalid"}, "detail":"On POST"}, "post"),
    ("reverse", {"errors":["执行写入时",{"message":"令牌无效"}]}, "write"),
    ("split", {"message":"API key revoked","detail":"read-only"}, "permission"),
    ("array", {"message":"此密钥已暂停","errors":[{"detail":{"message":"访问音频时"}}]}, "audio"),
]:
    boundary("review43-"+name,403,body,"limited","scope_"+scope,"scope_"+scope)
for body in [
    "API key gpt4 invalid", {"message":"令牌无效","detail":"令牌无效"},
    "备用密钥已停用", "For an unknown purpose: token revoked", "The other API key is invalid",
    "仅供预览。令牌无效", "附加说明。此密钥已停用", "API key revoked. Another sentence.",
    {"message":"密钥已撤销","errors":[{"message":{"detail":"还可以正常使用"}}]},
    {"message":"This key is invalid","error":{"message":"It works here."}},
    {"detail":"other","message":"API key expired"},
    {"errors":[{"message":"密钥已暂停"}, "此密钥仍可用"]},
]:
    boundary("review43-residual",403,body,"unconfirmed","unconfirmed")
for body, kind in [
    ("该令牌已被撤销，请重新申请","dead"), ("此密钥已暂时停用，请联系平台","paused"),
    ({"message":"HTTP 401: Your token is invalid.","detail":"request_id: abcd-1234"},"dead"),
    ({"errors":[1,"API key expired",{"message":"request_id: abcd-1234"}]},"dead"),
    ({"message":{"message":"This API key has been revoked"}},"dead"),
    ({"errors":[{"detail":"此密钥已暂停"}, {"message":"请联系平台"}]},"paused"),
]:
    boundary("review43-pure",403,body,kind,"key_invalid" if kind=="dead" else "paused")
boundary("review43-list",200,dict(listed,errors=[{"message":"令牌无效"}],detail="执行写入时"),"limited","scope_write")
boundary("review43-list",200,dict(listed,message="Token revoked",detail="It still works."),"unconfirmed","unconfirmed")
boundary("review43-code",403,{"error":{"code":"invalid_api_key","message":"Authentication error."},
                                "detail":"See the dashboard."},"dead","key_invalid")

OUT = Path(__file__).with_name("verdicts.json")
TEXT = json.dumps(ROWS, ensure_ascii=False, indent=0) + "\n"

if __name__ == "__main__":
    OUT.write_text(TEXT)
    print(len(ROWS), "rows ->", OUT.name)
