"""Turn a pasted, messy message into vault rows: name, address and key.

Never guesses an address: a key is paired with one only when the text makes the
pairing plain, or the key's own format names its official vendor. Server logins,
scanning platforms and login tokens are skipped. Reports carry only names,
hosts and the last four characters.
"""
from copy import deepcopy
import json
import os
import re
import stat
import time
from urllib.parse import urlsplit

from vault_write import commit, place, upsert
from provider_directory import PRIVATE, provider
from usable import direct_site
from v5_state import canon, site, testable, upgrade
from vault import HttpError
from vault_data import PublicFields, VaultError, api_key, read_limited
from vault_upstream import RefreshExpired

MAX_TEXT = 256 * 1024
TAG = "AI 收件"

TLD = ("com|cn|ai|io|net|org|in|top|cc|xyz|dev|app|me|co|pro|site|fun|vip|chat|cloud|tech|online|link|live|shop|art|icu|"
       "one|run|so|sh|im|to|us|uk|jp|de|fr|hk|tw|sg|info|biz|club|space|store|ltd|work|world|zone")
URL = re.compile(r"""(?i)(?<![A-Za-z0-9_@.\-/])(?:https?://[^\s"'<>，。；、（）()【】\[\]`|{}]+|"""
                 r"""(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:""" + TLD + r""")(?![A-Za-z0-9_.\-@])(?::\d+)?(?:/[A-Za-z0-9._~/\-]*)?)""")
TOKEN = re.compile(r"[A-Za-z0-9_\-.+/~*…]{12,}={0,2}")
PREFIX = re.compile(r"(?:sk-|sk_|fm_|AIza|xai-|gsk_|nvapi-|pplx-|tp-)")
LOGIN = re.compile(r"(?i)(?:sk-ant-(?:oat|ort|sid)|eyJ|sess-|session-|oauth-|refresh-|rt[-_])")
FOREIGN = re.compile(r"(?:sk_live|sk_test|rk_live|pk_|ghp_|gho_|github_pat|AKIA|LTAI|xox[abp]-|glpat-|npm_)")
KEY_LABEL = re.compile(r"""(?i)(?:key|token|密钥|秘钥|令牌|密匙|\bsk)["'`]?\s*(?:是|为|is)?\s*[:：=]?\s*(?:bearer\s+)?["'`]?$""")
FOREIGN_LABEL = re.compile(r"(?i)(?:aws|github|gitlab|telegram|bot|cloudflare|stripe|secret_access|access_key_secret)")
PASSWORD = re.compile(r"(?i)(?:password|passwd|\bpwd\b|密码|口令|提取码|cookie|session(?:id)?)\s*(?:是|为|is)?\s*[:：=]?\s*[^\s，。；,;]+")
NON_MODEL = re.compile(
    r"(?i)(?:\bssh\b|root@|服务器\s*(?:登录|密码|账号|帐号|ip|地址\s*[:：]?\s*\d)|vps.{0,8}(?:密码|root|登录)|"
    r"端口\s*[:：]?\s*22\b|用户名?\s*[:：]?\s*root\b|扫描|资产清单|弱口令|肉鸡|私钥|PRIVATE KEY)")
PEM = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\Z)", re.S)
SEPARATOR = re.compile(r"^\s*(?:[-=*_—─]{3,}|```.*|#{1,6}\s.*)?\s*$")
IGNORED_HOSTS = ("github.com", "t.me", "telegram.me", "discord.gg", "discord.com", "qq.com", "weixin.qq.com",
                 "bilibili.com", "zhihu.com", "youtube.com", "google.com", "apifox.com")
API_HINT = re.compile(r"(?i)(?:\bapi\s*[:：=]|base[_ ]?url|api[_ ]?base|api[_ ]?url|endpoint|接口|请求地址|api\s*地址)")
MODEL_NAME = re.compile(r"(?i)^(?:claude|gpt|gemini|qwen|deepseek|glm|llama|doubao|moonshot|kimi|mistral|minimax|ernie|hunyuan|o\d)[-.]")
LABELS = re.compile(
    r"(?i)(?:\b[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+\b|名称|名字|站点名?|中转站?地址|接口地址|请求地址|地址|网址|链接|官网|注册后?(?:使?用)?|"
    r"base[_ ]?url|api[_ ]?base|api[_ ]?url|api[_ ]?key|apikey|endpoint|\bapi\b|\bkey\b|\bsk\b|\btoken\b|\burl\b|"
    r"\bname\b|密钥|秘钥|密匙|令牌|接口|\bexport\b|\bset\b|\bbearer\b)")
NOT_A_NAME = re.compile(r"(?i)^(?:主|备|备用|主力|主号|副号|新|旧|第?\s*[一二三四五六七八九十\d]+\s*(?:个|号|条)?)$")
ADDRESS_FIELD = re.compile(r"(?i)^(?:.*base_?url|api_?base|api_?url|endpoint|url|website(?:url)?|host|地址|接口地址)$")
KEY_FIELD = re.compile(r"(?i)^(?:.*api_?key|.*auth_token|.*oauth_token|key|token|sk|access_token|refresh_token|密钥|令牌)$")
NAME_FIELDS = ("name", "label", "title", "名称", "站点")
SERVER_FIELDS = re.compile(r"(?i)^(?:password|passwd|密码|ssh|private_?key|username|ssh_?port)$")


def official_address(key):
    """Only formats that belong to exactly one vendor."""
    if key.startswith("sk-ant-api"):
        return "https://api.anthropic.com"
    if key.startswith(("sk-proj-", "sk-svcacct-")) or "T3BlbkFJ" in key:
        return "https://api.openai.com"
    if key.startswith("sk-or-v1-"):
        return "https://openrouter.ai/api/v1"
    if re.fullmatch(r"AIza[A-Za-z0-9_-]{35}", key):
        return "https://generativelanguage.googleapis.com"
    if key.startswith("xai-"):
        return "https://api.x.ai"
    return ""


def address(raw):
    """Return (url or "", reason). None means the link is not an API address at all."""
    text = raw.rstrip(".,:;!?/")
    if "://" not in text:
        text = "https://" + text
    try:
        parts = urlsplit(text)
        host = (parts.hostname or "").lower()
        port = parts.port
    except ValueError:
        return "", "地址无法识别"
    if any(host == h or host.endswith("." + h) for h in IGNORED_HOSTS) and not host.endswith("googleapis.com"):
        return None, ""
    if parts.scheme.lower() != "https" or port not in (None, 443):
        return "", "地址不是标准 https 域名"
    path = re.sub(r"(?:/chat/completions|/completions|/messages|/models|/embeddings)/?$", "", parts.path).rstrip("/")
    path = re.sub(r"(?i)^/(?:register|login|sign-?up|console|panel|dashboard|token|keys|topup|pricing|docs?)(?:/.*)?$", "", path)
    try:
        return canon("https://" + host + path, "other"), ""
    except (ValueError, VaultError, HttpError):
        return "", "地址路径不受支持"


def looks_like_key(token, before, has_address):
    if PREFIX.match(token):
        return len(token) >= 16
    mixed = bool(re.search(r"[A-Za-z]", token) and re.search(r"\d", token))
    if KEY_LABEL.search(before):
        return len(token) >= 16 and mixed
    return (has_address and len(token) >= 28 and mixed and len(re.findall(r"\d", token)) >= 4
            and "/" not in token and not MODEL_NAME.match(token)
            and not re.fullmatch(r"[0-9a-fA-F-]{32,}", token))


def clean_name(text):
    text = re.sub(r"^\s*(?:\d{1,2}\s*[.、)）]|[-*+•])\s*", "", text)
    text = re.sub(r"^\s*(?:还有|另外|然后|以及)", "", LABELS.sub(" ", text))
    text = re.sub(r"""[\[\]【】()（）"'`|<>{}*#=:：,，;；~]+""", " ", text)
    text = re.sub(r"\s+", " ", text).strip(" -—_./、。+&$")
    if (not 2 <= len(text) <= 24 or not re.search(r"[A-Za-z一-鿿]", text) or NOT_A_NAME.match(text)
            or re.search(r"[！？。!?]|密码|口令|bearer|这是|帮我|新买|存一下|下面|以下|如下", text, re.I) or PRIVATE.search(text)
            or any(len(run) >= 10 and re.search(r"\d", run) and re.search(r"[A-Za-z]", run)
                   for run in re.findall(r"[A-Za-z0-9]+", text))):
        return ""
    return text


class Found:
    def __init__(self):
        self.rows, self.passwords = [], []

    def skip(self, reason, name="", tail=""):
        row = dict(name=name, url="", key=None, tail=tail, reason=reason, result="跳过", provider="other")
        if not any(x["result"] == "跳过" and (x["name"], x["reason"], x["tail"]) == (name, reason, tail)
                   for x in self.rows):
            self.rows.append(row)

    def add(self, token, url, why, name, claude):
        """url is None when the text offered no address at all."""
        if LOGIN.match(token):
            return self.skip("账号登录令牌不入库", name, token[-4:])
        if ".." in token or "*" in token or "…" in token:
            return self.skip("密钥不完整", name)
        try:
            key = api_key(token.rstrip("."))
        except VaultError:
            return self.skip("不是可用的 API Key", name)
        reason = why
        if url is None:
            url = official_address(key)
            if url:
                url, reason = canon(url, "other"), "按密钥格式补了官方地址"
        if not url:
            url, reason = "", "缺地址：" + (why or "文字里没有能确定对应的地址，不猜")
        host = site(dict(base_url=url)) if url else ""
        kind = "gemini" if host == "generativelanguage.googleapis.com" else \
            provider("claude" if claude or key.startswith("sk-ant-") else "other", name, url)
        if url:
            url = canon(url, kind)
        self.rows.append(dict(name=name or host or "缺地址的钥匙", generic=not name, url=url, key=key,
                              tail=key[-4:] if len(key) >= 16 else "", reason=reason, result="", provider=kind))


def json_records(node, name, found):
    """Walk structured input. A named object, or one holding both fields, is one line."""
    if isinstance(node, list):
        for child in node:
            json_records(child, "", found)
        return
    if not isinstance(node, dict):
        return
    keys, urls, nested, flags = [], [], [], {"server": False, "claude": False}
    own = next((clean_name(node[f]) for f in NAME_FIELDS if isinstance(node.get(f), str)), "") or name

    def record(child):
        direct = [k for k, v in child.items() if isinstance(v, str)]
        return (any(f in child for f in NAME_FIELDS) or "settingsConfig" in child or
                any(KEY_FIELD.match(k) for k in direct) and any(ADDRESS_FIELD.match(k) for k in direct))

    def gather(obj):
        for field, value in obj.items():
            if SERVER_FIELDS.match(str(field)) and value:
                flags["server"] = True
                if isinstance(value, str):
                    found.passwords.append(value)
            elif "ANTHROPIC" in str(field):
                flags["claude"] = True
            if isinstance(value, dict):
                if record(value):
                    generic = str(field) in ("env", "auth", "config", "settingsConfig", "options")
                    nested.append((value, own if generic else clean_name(str(field))))
                else:
                    gather(value)
            elif isinstance(value, list):
                nested.append((value, ""))
            elif isinstance(value, str):
                if NON_MODEL.search(value) and str(field) in NAME_FIELDS + ("category", "type", "note", "备注"):
                    flags["server"] = True
                if KEY_FIELD.match(str(field)):
                    if len(value) >= 12:
                        keys.append(value.strip())
                elif ADDRESS_FIELD.match(str(field)):
                    hit = URL.search(value)
                    if hit:
                        urls.append((bool(API_HINT.search(str(field))), address(hit[0])))
                elif "\n" in value and "base_url" in value:  # codex TOML inside a CC Switch export
                    for m in re.finditer(r"""(?m)^\s*base_url\s*=\s*["']([^"']+)["']""", value):
                        urls.append((True, address(m[1])))

    gather(node)
    if flags["server"]:
        if keys or urls or node:
            found.skip("非模型（服务器登录或非模型服务）", own)
        return
    if keys:
        pool = [u for u in urls if u[0] and u[1][0] is not None] or [u for u in urls if u[1][0] is not None]
        places = {place(u[1][0]) if u[1][0] else u[1][1] for u in pool}
        if not pool:
            url, why = None, ""
        elif len(places) == 1:
            url, why = sorted(pool, key=lambda u: -len(u[1][0]))[0][1]
        else:
            url, why = "", "同一条里有多个地址"
        for token in dict.fromkeys(keys):
            found.add(token, url, why, own, flags["claude"])
    for child, child_name in nested:
        json_records(child, child_name, found)


def take_json(text, found):
    """Consume JSON values; return what is left of the message."""
    decoder, out, last = json.JSONDecoder(), [], 0
    for m in re.finditer(r"[{\[]", text):
        if m.start() < last:
            continue
        try:
            value, end = decoder.raw_decode(text, m.start())
        except (ValueError, RecursionError):
            continue
        if not isinstance(value, (dict, list)) or not any(isinstance(x, dict) for x in
                                                          (value if isinstance(value, list) else [value])):
            continue
        out.append(text[last:m.start()])
        last = end
        json_records(value, "", found)
    out.append(text[last:])
    return "\n\n".join(out)


def scan(line, has_address):
    """One line into ordered events plus the words left over."""
    events, rest = [], line
    for m in URL.finditer(line):
        url, why = address(m[0])
        if url is not None:
            events.append((m.start(), "url", url, why, bool(API_HINT.search(line[:m.start()]))))
        rest = rest[:m.start()] + " " * len(m[0]) + rest[m.end():]
    foreign = []
    for m in TOKEN.finditer(rest):
        token, before = m[0].rstrip("."), rest[:m.start()]
        if FOREIGN.match(token) or FOREIGN_LABEL.search(before) and KEY_LABEL.search(before):
            foreign.append(m)
        elif LOGIN.match(token) and len(token) >= 20 or looks_like_key(token, before, has_address):
            events.append((m.start(), "key", token, "", False))
    words = rest
    for m in sorted([*foreign, *TOKEN.finditer(rest)], key=lambda x: -x.start()):
        if any(e[1] == "key" and e[0] == m.start() for e in events) or m in foreign:
            words = words[:m.start()] + " " * len(m[0]) + words[m.end():]
    return sorted(events), clean_name(words), len(foreign)


def take_block(lines, number, found):
    body = "\n".join(lines)
    server_login = PASSWORD.search(body) and re.search(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])", body)
    if NON_MODEL.search(body) or "__PEM__" in body or server_login:
        if URL.search(body) or TOKEN.search(body) or re.search(r"\d+\.\d+\.\d+\.\d+", body) or "__PEM__" in body:
            found.skip("非模型（服务器登录或非模型服务）", "第 %d 段" % number)
        return
    stripped = []
    for line in lines:
        for m in PASSWORD.finditer(line):
            found.passwords.append(re.split(r"[:：=\s是为]+", m[0])[-1])
        cleaned = PASSWORD.sub(" ", line)
        if cleaned != line:
            found.skip("非模型（账号密码）", "第 %d 段" % number)
        stripped.append(cleaned)
    has_address = any(address(m[0])[0] for line in stripped for m in URL.finditer(line))
    rows = [scan(line, has_address) for line in stripped]
    if any(r[2] for r in rows):
        found.skip("非模型（其他平台的密钥）", "第 %d 段" % number)
    # Pairs written on one line are settled first and are never inherited by others.
    keys, loose, title = [], [], ""
    for (events, words, _), line in zip(rows, stripped):
        claude = "ANTHROPIC" in line
        urls = [e for e in events if e[1] == "url"]
        here = [e for e in events if e[1] == "key"]
        if words and not here:
            title = words
            loose.append(("name", words))
        if here and urls:
            places = {place(u[2]) if u[2] else u[3] for u in urls}
            for i, k in enumerate(here):
                if len(places) == 1:
                    pick = max(urls, key=lambda u: len(u[2]))
                elif len(urls) == len(here):
                    pick = urls[i]
                else:
                    pick = None
                entry = dict(token=k[2], url=pick[2] if pick else "", why=pick[3] if pick else "同一行有多个地址",
                             name=words or title, same=True, claude=claude)
                keys.append(entry)
                loose.append(("done", None))
        elif here:
            for k in here:
                entry = dict(token=k[2], url=None, why="", name=words, same=False, title=title, claude=claude)
                keys.append(entry)
                loose.append(("key", entry))
                if words:
                    title = ""
        else:
            for u in urls:
                loose.append(("url", u))
    pair(loose)
    for entry in keys:
        token, url = entry["token"], entry["url"]
        vendor = official_address(token)
        # A vendor's own key format only follows a nearby address to that vendor.
        if (url and vendor and not entry["same"]
                and site(dict(base_url=url)) != urlsplit(vendor).hostname):
            url, entry["why"] = None, ""
        found.add(token, url, entry["why"], entry["name"] or entry.get("title", ""), entry["claude"])


def pair(loose):
    """Give standalone keys their address only when the layout leaves no doubt."""
    groups = []  # consecutive addresses count as one choice
    for kind, value in loose:
        if kind == "url" and groups and groups[-1][0] == "url":
            groups[-1][1].append(value)
        elif kind == "url":
            groups.append(("url", [value]))
        else:
            groups.append((kind, value))
    order = [(k, v) for k, v in groups if k in ("url", "key")]
    if not any(k == "url" for k, _ in order):
        return

    def choose(run):
        preferred = [u for u in run if u[4]] or run
        if len({place(u[2]) if u[2] else u[3] for u in preferred}) != 1:
            return "", "相邻有多个不同地址"
        best = max(preferred, key=lambda u: len(u[2]))
        return best[2], best[3]

    places = {choose(v) for k, v in order if k == "url"}
    kinds = [k for k, _ in order]
    if kinds[0] == "url" and (kinds[-1] == "key" or len(places) == 1):
        current, used = None, False
        for kind, value in groups:
            if kind == "url":
                current, used = choose(value), False
            elif kind == "done":
                current = None
            elif kind == "name" and used:
                current = None  # another record starts; do not lend it this address
            elif kind == "key":
                if current:
                    value["url"], value["why"] = current
                    used = True
    elif len(kinds) == 2 and kinds == ["key", "url"] or (
            len(kinds) % 2 == 0 and kinds == ["key", "url"] * (len(kinds) // 2)):
        for i in range(0, len(order), 2):
            order[i][1]["url"], order[i][1]["why"] = choose(order[i + 1][1])
    else:
        for kind, value in order:
            if kind == "key":
                value["why"] = "地址和钥匙的对应关系不清楚"


def parse(text):
    found = Found()
    text = PEM.sub("\n__PEM__\n", text.replace("\r", "").replace("　", " ").replace("﻿", ""))
    text = take_json(text, found)
    blocks, block = [], []
    for line in text.split("\n") + [""]:
        heading = re.match(r"^\s*#{1,6}\s+(.*)$", line)
        if SEPARATOR.match(line):
            if block:
                blocks.append(block)
                block = []
            if heading:
                block = [heading[1]]
        else:
            block.append(line)
    if block:
        blocks.append(block)

    def has(lines, pattern):
        return any(pattern.search(line) for line in lines)

    def keyed(lines):
        return any(e[1] == "key" for line in lines for e in scan(line, True)[0])

    merged = []
    for lines in blocks:
        previous = merged[-1] if merged else None
        # "name / address" then, after a blank line, the keys that belong to it.
        if (previous and not keyed(previous) and keyed(lines) and not has(lines, URL)
                and not has(previous, NON_MODEL) and not has(lines, NON_MODEL)):
            previous.extend(lines)
        else:
            merged.append(list(lines))
    for number, lines in enumerate(merged, 1):
        take_block(lines, number, found)
    secrets = [x["key"].casefold() for x in found.rows if x["key"]] + \
        [p.casefold() for p in found.passwords if len(p) >= 4]
    for row in found.rows:
        if any(s in row["name"].casefold() for s in secrets):
            row["name"] = site(dict(base_url=row["url"])) if row["url"] else "未命名"
            row["generic"] = True
    return found.rows


def run(store, text):
    """Import and return (vault id, report). Raises before changing anything on bad input."""
    found = parse(text)
    with store.locked() as fd:
        vid, state = store.load(fd)
        updated = deepcopy(state)
        upgrade(updated)
        baseline = deepcopy(updated)
        keyed = [x for x in found if x["key"]]
        for line in sorted(keyed, key=lambda x: not x["url"]):
            row = upsert(updated["items"], line, [TAG])
            if line["result"] == "新增" or line.get("filled"):
                row["watch_at"] = time.time()  # checked right after this; keep the timer off it
            elif line["url"] == "" and row["base_url"]:
                line.update(url=row["base_url"], reason="库里已有这把钥匙")
        upgrade(updated)
        saved = commit(store, fd, vid, updated) if updated != baseline else None
        privacy = PublicFields(updated["items"].values())
    report = []
    for x in found:
        row = updated["items"].get(x.get("id"))
        name = row["label"] if row else x["name"]
        url = row["base_url"] if row else x["url"]
        report.append(dict(name=privacy.clean(name, "未命名"), host=site(dict(base_url=url)) if url else "",
                           tail=x["tail"], result=x["result"], reason=x["reason"], id=x.get("id"),
                           fresh=x["result"] == "新增" or bool(x.get("filled"))))
    return vid, dict(lines=report, backup=str(saved) if saved else "")


def verify(service, store, vid, report, test=False):
    """Balance and model list for new rows: free reads only. With `test`, relays are also really asked
    (at most usable.LIMIT models each). The number of paid requests sent is kept in the report."""
    results, seen, paid = [], set(), [0]
    send = service.send

    def counted(row, path, payload, guard):
        paid[0] += payload is not None  # a request with a body is a model call; reads are free
        return send(row, path, payload, guard)
    service.send = counted
    for line in report["lines"]:
        ident = line["id"]
        if not line["fresh"] or ident in seen:
            continue
        seen.add(ident)

        def read_row():
            with store.locked() as fd:
                return store.load(fd)[1]["items"][ident]

        row = read_row()
        if not testable(row):
            continue
        out = dict(name=line["name"], tail=line["tail"])
        failed = (HttpError, VaultError, RefreshExpired, OSError, ValueError, TypeError)
        try:
            service.remote(vid, "items", ident, "check", {"what": ["models", "quota"]}, time.monotonic() + 58)
        except failed:
            out["quota"] = "这次没查成，稍后自动再查"
        try:
            row = read_row()
            out.setdefault("quota", row["quota_v5"]["display"])
            out["models"] = len(row["models"])
            if row["health"]["state"] == "error":
                out["problem"] = row["health"]["detail"]
            official = direct_site(site(row))
            if official or test:  # for a vendor this is a free list read that judges the key
                service.remote(vid, "items", ident, "check", {"what": ["usable"]}, time.monotonic() + 58)
            record = read_row().get("usable") or {}
            if not official and not test:
                out["speed"] = "还没测过"
            elif official:
                out["speed"] = "官方线路不测速" + ("" if record.get("ok", True) else "；" + str(record.get("title")))
            elif record.get("ok"):
                best = record["models"][0]
                out["speed"] = "能用，%s %s ms" % (best["name"], best.get("first_ms") or best.get("ms"))
            else:
                out["speed"] = "用不了：" + str(record.get("title", "没测成"))
        except failed:
            out.setdefault("speed", "没测成")
        results.append(out)
    service.send = send
    report["paid"] = paid[0]
    return results


def read_source(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    return decode(read_limited(fd, MAX_TEXT))


def decode(body):
    for encoding in ("utf-8-sig", "gb18030"):
        try:
            return body.decode(encoding)
        except UnicodeDecodeError:
            pass
    raise VaultError("文件不是文本")


def wipe(path):
    """Overwrite then unlink. On SSD/APFS the overwrite is best effort only."""
    fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
            os.write(fd, os.urandom(info.st_size))
            os.fsync(fd)
    finally:
        os.close(fd)
    os.unlink(path)


def text(report, checks, vault):
    out = []
    for x in report["lines"]:
        out.append(" | ".join((x["name"] or "—", x["host"] or "—", "…" + x["tail"] if x["tail"] else "—",
                               x["result"] + ("（%s）" % x["reason"] if x["reason"] else ""))))
    if not report["lines"]:
        out.append("没有认出任何钥匙。")
    count = lambda name: sum(x["result"] == name for x in report["lines"])
    out.append("新增 %d，已存在 %d，跳过 %d" % (count("新增"), count("已存在"), count("跳过")))
    for c in checks:
        out.append("检查 %s …%s：余额 %s；模型 %s 个；实测 %s%s" % (
            c["name"], c["tail"], c.get("quota") or "—", c.get("models", "—"), c.get("speed", "—"),
            "；" + c["problem"] if c.get("problem") else ""))
    if "paid" in report:
        out.append("共发了 %d 次付费请求。" % report["paid"])
    if report["backup"]:
        out.append("回滚：cp '%s' '%s'" % (report["backup"], vault))
    else:
        out.append("没有变化，未改写钥匙库。")
    return "\n".join(out)
