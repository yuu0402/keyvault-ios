"""One-time local directory of provider labels and public service URLs. No credential import."""
from collections import Counter
from contextlib import closing
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import sqlite3

from live_sources import _safe_source, TOML_LITERAL, TOML_TABLE, MAX_CONFIG
from vault_data import PublicFields, VaultError, read_limited, strict_json
from v5_state import OFFICIAL, canon, site

FIELD = "directory_v7"
ALIASES = {"xingchi", "cpa", "anyrouter", "openai-official"}
SKIP = re.compile(r"excluded-example|backdoor|master", re.I)
PRIVATE = re.compile(r"@|://|(?:sk|sess|dv1)[-_]|bearer|[a-z0-9_-]{28,}|[\x00-\x1f]", re.I)


def address(value):
    if not isinstance(value, str) or PRIVATE.search(value.removeprefix("https://")) or SKIP.search(value):
        return ""
    try:
        return canon(value, "")
    except (ValueError, VaultError):
        return ""


def provider(app, name, url):
    host = site(dict(base_url=url))
    if "百炼" in name or host in ("dashscope.aliyuncs.com", "dashscope-intl.aliyuncs.com"):
        return "qwen"
    if host == "api.openai.com":
        return "openai"
    if host == "api.anthropic.com":
        return "anthropic"
    if app in ("claude", "claude-desktop"):
        return "anthropic"
    if app == "gemini":
        return "gemini"
    return "openai" if app == "codex" else "other"


def database(db):
    _safe_source(db)
    # Only project a public address; settings_config never leaves SQLite.
    sql = """SELECT p.app_type,p.name,p.category,e.url,
             CASE WHEN json_valid(p.settings_config) THEN
             coalesce(json_extract(p.settings_config,'$.env.ANTHROPIC_BASE_URL'),
                      json_extract(p.settings_config,'$.base_url')) END
             FROM providers p LEFT JOIN provider_endpoints e ON
             e.provider_id=p.id AND e.app_type=p.app_type
             WHERE p.app_type IN ('claude','claude-desktop','codex','gemini','openclaw','grokbuild')
             ORDER BY p.app_type,p.id,e.id LIMIT 257"""
    with closing(sqlite3.connect(db.as_uri()+"?mode=ro", uri=True, timeout=2)) as c:
        c.execute("PRAGMA query_only=ON")
        c.execute("PRAGMA trusted_schema=OFF")
        rows = c.execute(sql).fetchall()
    if len(rows) > 256:
        raise ValueError("provider directory exceeds local limit")
    for i,(app,name,category,endpoint,direct) in enumerate(rows,1):
        if not isinstance(name,str) or any(SKIP.search(str(x)) for x in (name,endpoint,direct)):
            continue
        account = bool(re.search(r"oauth|账号|账户|登录",name,re.I)) or "@" in name
        if PRIVATE.search(name) or len(name)>80 or not name.strip():
            name = app.title() + (" 账号 " if account else " 线路 ") + str(i)
        yield app,name.strip(),address(endpoint) or address(direct),"cc-switch",account


def clients(home):
    toml = home/".codex/config.toml"
    settings = home/".claude/settings.json"
    for p in (toml,settings):
        _safe_source(p)
    scope, urls = None, {}
    with toml.open(encoding="utf-8") as f:
        if os.fstat(f.fileno()).st_size > MAX_CONFIG:
            raise ValueError("配置超出限制")
        for line in f:
            if line.lstrip().startswith("["):
                m = TOML_TABLE.fullmatch(line)
                scope = m[1] if m and m[1] in ALIASES else None
                if scope:
                    if scope in urls:
                        raise ValueError("重复的服务商配置")
                    urls[scope] = ""
            elif scope and line.lstrip().startswith("base_url"):
                m = TOML_LITERAL.fullmatch(line)
                if m and m[1] == "base_url":
                    urls[scope] = m[3]
    for name,url in urls.items():
        if not SKIP.search(url):
            yield "codex",name,address(url),"Codex",False
    # One public URL only. Do not follow hooks, includes or environment references.
    raw = read_limited(os.open(settings,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),MAX_CONFIG)
    url = strict_json(raw).get("env",{}).get("ANTHROPIC_BASE_URL")
    if address(url):
        yield "claude","Claude Code",address(url),"Claude Code",False


def catalog(records, items):
    privacy = PublicFields(items.values())
    result = {}
    for app,name,url,src,account in records:
        if SKIP.search(name) or SKIP.search(url) or not all(privacy.safe(v) for v in (name,url)):
            continue
        kind = provider(app,name,url)
        if any(r["label"].casefold()==name.casefold() and r["base_url"]==url
               and r["provider"]==kind for r in items.values()):
            continue
        # No credential inference: a shared origin never links different named accounts.
        identity = (kind,name.casefold(),url,account)
        if url and not account and src != "cc-switch":
            hits = [k for k in result if k[0]==kind and k[2]==url and not k[3]]
            if len(hits)==1 and "cc-switch" in result[hits[0]]["tags"]:
                identity = hits[0]
        ident = sha256(json.dumps(identity).encode()).hexdigest()[:32]
        if ident in items:
            raise ValueError("目录标识冲突")
        row = result.setdefault(identity,dict(id=ident,label=name,base_url=url,provider=kind,
            kind="account",directory_entry=True,login_only=account,tags=[],
            is_relay=bool(url and site(dict(base_url=url)) not in OFFICIAL)))
        for tag in (src,app,name if name != row["label"] else ""):
            if tag and tag not in row["tags"]:
                row["tags"].append(tag)
    return list(result.values())


def checksum(rows):
    return sha256(json.dumps(rows,sort_keys=True).encode()).hexdigest()


def snapshot(store, records, apply=False, undo=None):
    with store.locked() as fd:
        vid,s = store.load(fd)
        unchanged = checksum({k:v for k,v in s.items() if k != FIELD})
        existing = s.get(FIELD)
        rows = catalog(records,s["items"]) if not undo else existing
        if undo:
            if not rows or checksum(rows)!=undo:
                raise ValueError("目录已变更，不能回退")
            s.pop(FIELD)
        elif existing is not None and existing!=rows:
            raise ValueError("不覆盖已变更的目录")
        elif not rows:
            raise ValueError("无可登记的服务商")
        elif apply:
            s[FIELD] = rows
        if undo or (apply and existing is None):
            store.save(fd,vid,s)
            v2,after = store.load(fd)
            if v2!=vid or after!=s or unchanged!=checksum({k:v for k,v in after.items() if k != FIELD}):
                raise ValueError("加密回读不一致")
            print("Encrypted read-back: all fields outside directory unchanged, including items and pairings.")
        print("directory", "removed" if undo else "saved" if apply else "plan",len(rows),
              dict(Counter(r["provider"] for r in rows)), "pending_url",sum(not r["base_url"] for r in rows),
              "login_labels",sum(r["login_only"] for r in rows),"digest",checksum(rows))
        keys = [r for r in s["items"].values() if r["kind"]=="api_key"]
        print("unchanged prior keys",dict(Counter(r["provider"] for r in keys)),
              "quota",dict(Counter(r.get("quota_v5",{}).get("state") for r in keys)),
              "probes",dict(Counter(r.get("probe_v5",{}).get("verdict") for r in keys)),
              "last_daily_run",s.get("last_daily_run"))
        return rows
