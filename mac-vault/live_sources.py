"""Owner-authorized, read-only API provider projection. No OAuth/session sources."""
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import sys

from vault_data import OFFICIAL, VaultError, base_url, item_from_record, label, read_limited, strict_json

MAX_CONFIG = 1024 * 1024
TOML_TABLE = re.compile(r"^\s*\[model_providers\.([A-Za-z0-9_-]+)\]\s*(?:#.*)?$")
TOML_LITERAL = re.compile(r"""^\s*([A-Za-z0-9_-]+)\s*=\s*(['"])([^'"\\\r\n]+)\2\s*(?:#.*)?$""")


def active_codex_url(config):
    """Accept only a literal, selected section. Ambiguity disables the candidate."""
    if not isinstance(config, str) or len(config) > MAX_CONFIG:
        return None
    if any(mark in config for mark in ('"""', "'" * 3)):
        return None
    scope, selectors, direct = "", [], []
    providers = {}
    for line in config.splitlines():
        if line.lstrip().startswith("["):
            table = TOML_TABLE.fullmatch(line)
            scope = table[1] if table else None
            continue
        found = TOML_LITERAL.fullmatch(line)
        if not found:
            if re.match(r"^\s*(base_url|model_provider)\s*=", line):
                return None
            continue
        field, value = found[1], found[3]
        if scope == "" and field == "model_provider":
            selectors.append(value)
        elif scope == "" and field == "base_url":
            direct.append(value)
        elif scope and field == "base_url":
            providers.setdefault(scope, []).append(value)
    if selectors:
        if len(selectors) != 1 or direct:
            return None
        values = providers.get(selectors[0], [])
        if not values and selectors[0] == "openai":
            return OFFICIAL["openai"]
        return values[0] if len(values) == 1 else None
    return (direct[0] if len(direct) == 1 else None) if direct else (
        OFFICIAL["openai"] if not providers else None)


def provider_item(name, app, config):
    if not isinstance(config, dict):
        raise VaultError("供应商设置格式无效")
    if app == "claude":
        env = config.get("env")
        if not isinstance(env, dict):
            raise VaultError("没有 API key 字段")
        # ANTHROPIC_AUTH_TOKEN, hooks and every other field are ignored.
        key = env.get("ANTHROPIC_API_KEY")
        provider, url = "anthropic", env.get("ANTHROPIC_BASE_URL", OFFICIAL["anthropic"])
    elif app == "codex":
        auth = config.get("auth")
        if not isinstance(auth, dict):
            raise VaultError("没有 API key 字段")
        key, provider = auth.get("OPENAI_API_KEY"), "openai"
        url = active_codex_url(config.get("config"))
    else:
        raise VaultError("仅支持确认的 API 供应商类型")
    row = item_from_record(dict(label=name, provider=provider, api_key=key, base_url=url))
    row["source"] = "cc-switch:" + app
    return row


def provider_rows(name, app, config):
    if not isinstance(config, dict) or app not in ("claude", "codex"):
        return []
    try:
        label(name)
    except VaultError:
        name = "CC Switch API 配置"
    out = []
    def make(key, provider, raw_url, auth="api-key"):
        try:
            url = base_url(raw_url, provider)
        except (VaultError, ValueError):
            url = None
        if auth == "relay-bearer" and (not url or url == OFFICIAL["anthropic"]):
            return  # Opaque official/ambiguous auth tokens are not API keys.
        try:
            row = item_from_record(dict(label=name, provider=provider, base_url=url, api_key=key),
                                   allow_pending=True)
        except VaultError:
            return
        row.update(source="cc-switch:" + app, auth_style=auth)
        out.append(row)
    if app == "claude" and isinstance(config.get("env"), dict):
        env = config["env"]
        make(env.get("ANTHROPIC_API_KEY"), "anthropic", env.get("ANTHROPIC_BASE_URL"))
        if env.get("ANTHROPIC_AUTH_TOKEN") != env.get("ANTHROPIC_API_KEY"):
            make(env.get("ANTHROPIC_AUTH_TOKEN"), "anthropic", env.get("ANTHROPIC_BASE_URL"), "relay-bearer")
    if app == "codex" and isinstance(config.get("auth"), dict):
        make(config["auth"].get("OPENAI_API_KEY"), "openai", active_codex_url(config.get("config")))
    return out


def account_metadata(home, app):
    # Supported status commands only. Never read the account credential cache directly.
    base = home/".npm-global/bin"
    command = (("claude","auth","status","--json") if app == "anthropic" else ("codex","login","status"))
    try:
        run = subprocess.run((str(base/command[0]), *command[1:]), timeout=6, check=False,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd="/private/tmp", text=True)
        if app == "anthropic":
            logged = json.loads(run.stdout).get("loggedIn")
            status = "signed_in" if logged is True else "signed_out" if logged is False else "unknown"
        else:
            text = run.stdout + "\n" + run.stderr
            status = ("signed_in" if re.search(r"(?im)^logged in using (chatgpt|an api key)", text) else
                      "signed_out" if re.search(r"(?im)^not logged in(?:\s|$)", text) else "unknown")
    except (OSError, ValueError, subprocess.SubprocessError, AttributeError):
        status = "unknown"
    return {"state": status, "expires_at": None}


def _safe_source(path):
    s = path.lstat()
    if (not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or
            s.st_nlink != 1 or path.parent.is_symlink()):
        raise VaultError("来源不是受支持的本机普通文件")


def inspect_local(home):
    rows, problems = [], []
    db = home / ".cc-switch" / "cc-switch.db"
    try:
        _safe_source(db)
        with sqlite3.connect(db.as_uri()+"?mode=ro", uri=True, timeout=1) as connection:
            connection.execute("PRAGMA query_only=ON")
            connection.execute("PRAGMA trusted_schema=OFF")
            records = connection.execute(
                "SELECT app_type,name,settings_config FROM providers "
                "WHERE app_type IN ('claude','codex') AND length(settings_config)<=? LIMIT 129",
                (MAX_CONFIG,)).fetchall()
        if len(records) > 128:
            raise VaultError("供应商条数超过上限")
        rejected = 0
        for app, name, value in records:
            try:
                batch = provider_rows(name, app, strict_json(value.encode("utf-8")))
                if not batch:
                    rejected += 1
                rows.extend(batch)
            except (VaultError, ValueError, TypeError, AttributeError, RecursionError):
                rejected += 1
        if rejected:
            problems.append(("cc-switch:非明确 API key 或不可绑定", rejected))
    except (OSError, sqlite3.Error, VaultError):
        problems.append(("cc-switch:不可只读打开", 1))
    for folder, filename, app, display in (
        (".claude", "settings.json", "anthropic", "Claude 本机账号（仅标签）"),
        (".codex", "config.toml", "codex", "Codex 本机账号（仅标签）"),
    ):
        config = home / folder / filename
        try:
            _safe_source(config)
        except (OSError, VaultError):
            continue
        row = item_from_record(dict(kind="account", provider=app, label=display))
        row["source"] = "local:profile"
        row["account_status"] = account_metadata(home, app)
        rows.append(row)
        if app == "anthropic":
            try:
                fd = os.open(config, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                for local in provider_rows("Claude 本机 API 设置", "claude",
                                           strict_json(read_limited(fd, MAX_CONFIG))):
                    local["source"] = "local:claude-api-config"
                    rows.append(local)
            except (OSError, VaultError, ValueError, RecursionError):
                pass
    return rows, problems


def read_owner_sources():
    policy = "(version 1)(allow default)(deny file-write*)(deny network*)"
    process = subprocess.run(
        ("/usr/bin/sandbox-exec", "-p", policy, "/usr/bin/python3", "-B", __file__, "--private-pipe"),
        cwd=Path(__file__).parent,
        env={"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin:"
             + str(Path.home()/".local/runtime/node/bin")},
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=15)
    if len(process.stdout) > 1024 * 1024:
        raise VaultError("来源投影过大")
    return strict_json(process.stdout)


if __name__ == "__main__":
    # The projection may carry owner API keys; it is never printable to a terminal or file.
    if sys.argv[1:] != ["--private-pipe"] or not stat.S_ISFIFO(os.fstat(1).st_mode):
        sys.exit(2)
    sys.stdout.write(json.dumps(inspect_local(Path.home()), ensure_ascii=True))
