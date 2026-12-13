"""CC Switch 4.0.52 direct API profiles only. No proxy, login or session mutation."""
from base64 import b64decode, b64encode
from contextlib import closing
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import stat
import tempfile

from live_sources import active_codex_url, provider_rows
from vault_data import MODEL, VaultError, read_limited, strict_json
from v5_state import fail, now, protocol, require, site

APPS = ("claude", "codex")


def obj(data):
    doc = strict_json(data) if data is not None else {}
    require(isinstance(doc, dict), 409)
    return doc


def dump(doc):
    return (json.dumps(doc, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode()


def read(path, limit=1024 * 1024):
    if path.parent.is_symlink():
        raise ValueError
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    info = os.fstat(fd)
    if info.st_uid != os.geteuid() or info.st_nlink != 1:
        os.close(fd)
        raise ValueError
    return read_limited(fd, limit)


def put(path, data):
    if data is None:
        path.unlink(missing_ok=True)
        return
    if path.parent.is_symlink():
        raise ValueError
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        try:
            os.fchmod(f.fileno(), 0o600)
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)


def fingerprint(b):
    return sha256(b).hexdigest() if b is not None else None


def pointer(app):
    return "currentProvider" + app.capitalize()


def affected(db, app, target):
    # Preserve full rows for audit, restore only columns we actually changed.
    cur = db.execute("SELECT * FROM providers WHERE app_type=? AND (is_current OR id=?) ORDER BY id",
                     (app, target))
    names = [c[0] for c in cur.description]
    return [dict(zip(names, row)) for row in cur]


def claude(row, model, before, defaults):
    doc = obj(before)
    env = doc.setdefault("env", {})
    require(isinstance(env, dict), 409)
    for k in list(env):
        if k in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL",
                 "ANTHROPIC_SMALL_FAST_MODEL", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
                 "CLAUDE_CODE_USE_FOUNDRY") or k.startswith("ANTHROPIC_DEFAULT_"):
            del env[k]
    doc.pop("apiKeyHelper", None)
    doc.pop("model", None)
    style = "ANTHROPIC_AUTH_TOKEN" if row.get("auth_style") == "relay-bearer" else "ANTHROPIC_API_KEY"
    route = {style: row["key"], "ANTHROPIC_BASE_URL": row["base_url"]}
    for k, v in defaults.items():
        if (k in ("ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                  "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_SMALL_FAST_MODEL")
                and isinstance(v, str) and MODEL.fullmatch(v)):
            route[k] = v
    if model:
        route["ANTHROPIC_MODEL"] = model
    env.update(route)
    return {"env": route}, dump(doc)


def codex(row, model, before, login):
    # Preserve unrelated tables (especially MCP and project trust); do not parse
    # or copy the contents of auth.json. Reject ambiguous TOML instead of guessing.
    text = (before or b"").decode()
    if any(mark in text for mark in ('"""', "'" * 3, "model_providers =", "model_providers=")):
        raise ValueError
    kept, scope = [], ""
    for line in text.splitlines(keepends=True):
        raw = line.strip()
        if raw.startswith("["):
            if not re.fullmatch(r"\[.+\]\s*(?:#.*)?", raw):
                raise ValueError
            scope = raw[1:raw.rfind("]")].strip()
            if "custom" in scope and scope != "model_providers.custom":
                raise ValueError
        if scope == "model_providers.custom":
            continue
        if not scope and re.match(r"^(model_provider|openai_base_url|base_url|experimental_bearer_token|model_catalog_json|profile)\s*=", raw):
            continue
        if not scope and model and re.match(r"^model\s*=", raw):
            continue
        kept.append(line)
    prefix = 'model_provider = "custom"\n' + ('model = ' + json.dumps(model) + '\n' if model else "")
    section = ('\n[model_providers.custom]\nname = "Example"\nwire_api = "responses"\nbase_url = ' +
               json.dumps(row["base_url"]) + '\nrequires_openai_auth = ' + str(login).lower() + '\n')
    config = prefix + section
    live = prefix + "".join(kept) + "\n" + section + 'experimental_bearer_token = ' + json.dumps(row["key"]) + "\n"
    return {"auth": {"OPENAI_API_KEY": row["key"]}, "config": config}, live.encode()


class Switch:
    def __init__(self, root, claude_file, codex_file, backups, codec):
        self.root, self.backups, self.codec = root, backups, codec
        self.db = root / "cc-switch.db"
        self.files = {"settings": root / "settings.json", "claude": claude_file, "codex": codex_file}

    def connect(self, mode):
        s = self.db.lstat()
        if not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or self.root.is_symlink():
            raise ValueError
        db = sqlite3.connect(self.db.as_uri() + "?mode=" + mode, uri=True, timeout=2)
        db.execute("PRAGMA trusted_schema=OFF")
        return db

    @staticmethod
    def linked(config, app, rows):
        if app == "codex" and isinstance(config.get("auth"), dict):
            key = config["auth"].get("OPENAI_API_KEY")
            url = active_codex_url(config.get("config"))
            for row in rows:
                if key and key == row.get("key") and url and url.rstrip("/") == row["base_url"]:
                    return row["id"]
        for item in provider_rows("CC", app, config):
            for row in rows:
                if row.get("key") == item["key"] and row["base_url"] == item["base_url"]:
                    return row["id"]
        return None

    def status(self, state):
        info = state.get("cc_backup", {})
        view = dict(available=False, detail="没有找到可用的 cc-switch", can_rollback=bool(info),
                    last_backup_at=info.get("at"), last_switch=info.get("switch"))
        for app in APPS:
            view[app] = dict(current_name="", item_id=None)
        try:
            settings = obj(read(self.files["settings"]))
            with closing(self.connect("ro")) as db:
                for app in APPS:
                    row = db.execute("SELECT name,settings_config FROM providers WHERE app_type=? "
                                     "AND (id=? OR is_current=1) ORDER BY (id=?) DESC LIMIT 1",
                                     (app, settings.get(pointer(app)), settings.get(pointer(app)))).fetchone()
                    if row:
                        view[app] = dict(current_name=row[0], item_id=self.linked(
                            obj(row[1].encode()), app, state["items"].values()))
            view.update(available=True, detail="")
        except Exception:
            pass
        return view

    def operate(self, state, vid, commit, row=None, app=None, model=None):
        try:
            with closing(self.connect("rw")) as db:
                db.execute("BEGIN IMMEDIATE")
                if row:
                    return self.activate(db, state, vid, commit, row, app, model)
                return self.restore(db, state, vid, commit)
        except (OSError, ValueError, sqlite3.Error, VaultError, AttributeError, TypeError, KeyError):
            fail(409, "switch_failed", "切换没有完成，请检查 cc-switch 配置和备份。")

    def direct(self, db, app):
        mode = obj(read(self.root / "live-state.json")).get("apps", {}).get(app, {})
        if mode.get("mode") == "proxy" or mode.get("attached") or (mode.get("stack") or {}).get("enabled"):
            raise ValueError
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='proxy_config'").fetchone():
            if db.execute("SELECT 1 FROM proxy_config WHERE app_type=? AND (enabled OR live_takeover_active)",
                          (app,)).fetchone():
                fail(409, "proxy_active", "请先在 cc-switch 里关闭线路接管。")

    def activate(self, db, state, vid, commit, row, app, model):
        require(app in APPS and row["base_url"] and row["kind"] == "api_key", 409)
        require((app == "claude") == (protocol(row) == "anthropic"), 409)
        self.direct(db, app)
        before = {k: read(self.files[k]) for k in ("settings", app)}
        settings = obj(before["settings"])
        if settings.get(app + "ConfigDir"):
            raise ValueError
        found, defaults = None, {}
        for ident, raw in db.execute("SELECT id,settings_config FROM providers WHERE app_type=? "
                                     "AND length(settings_config)<=1048576 LIMIT 512", (app,)):
            config = obj(raw.encode())
            if self.linked(config, app, [row]):
                found = ident
                defaults = config.get("env", {})
                if not model:
                    if app == "claude":
                        model = config.get("env", {}).get("ANTHROPIC_MODEL")
                    else:
                        match = re.search(r'(?m)^\s*model\s*=\s*"([a-zA-Z0-9_.:/@+-]{1,128})"', config["config"])
                        model = match[1] if match else None
                break
        if app == "claude":
            profile, live = claude(row, model, before[app], defaults)
        else:
            login = self.files[app].with_name("auth.json").is_file()
            if login and settings.get("preserveCodexOfficialAuthOnSwitch") is False:
                fail(409, "login_protected", "当前设置要求移除登录，请先在 cc-switch 里启用保留登录。")
            profile, live = codex(row, model, before[app], login)
        target = found or "example-" + secrets.token_hex(16)
        settings[pointer(app)] = target
        after = {"settings": dump(settings), app: live}
        key = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        prior = affected(db, app, target)
        snapshot = dict(id=key, app=app, target=target, created=not found, rows=prior,
                        before={k: b64encode(v).decode() if v is not None else None for k, v in before.items()},
                        after={k: fingerprint(v) for k, v in after.items()})
        self.backups.mkdir(mode=0o700, exist_ok=True)
        if self.backups.is_symlink() or self.backups.stat().st_mode & 0o077:
            raise ValueError
        folder = self.backups / key
        folder.mkdir(mode=0o700)
        sealed = self.codec("seal", vid, dump(snapshot))
        put(folder / "snapshot.bin", sealed)
        require(read(folder / "snapshot.bin", 4194332) == sealed, 409)
        if not found:
            db.execute("INSERT INTO providers(id,app_type,name,settings_config,is_current) VALUES(?,?,?,?,0)",
                       (target, app, row["label"], dump(profile).decode()))
        db.execute("UPDATE providers SET is_current=(id=?) WHERE app_type=? AND (is_current OR id=?)",
                   (target, app, target))
        state["cc_backup"] = dict(id=key, at=now(), sha=fingerprint(sealed),
                                  active=fingerprint(dump(affected(db, app, target))),
                                  switch=dict(app=app, label=row["label"], at=now()))
        row["last_used_at"] = now()
        self.publish(db, before, after, commit)
        return key

    def restore(self, db, state, vid, commit):
        info = state.get("cc_backup")
        if not info:
            fail(409, "no_backup", "还没有可以还原的切换备份。")
        key = info["id"]
        require(re.fullmatch(r"\d{8}T\d{12}Z", key), 409)
        sealed = read(self.backups / key / "snapshot.bin", 4194332)
        require(fingerprint(sealed) == info["sha"], 409)
        snap = obj(self.codec("open", vid, sealed))
        app, target = snap["app"], snap["target"]
        require(snap["id"] == key and app in APPS, 409)
        self.direct(db, app)
        before = {k: read(self.files[k]) for k in ("settings", app)}
        if (snap["after"] != {k: fingerprint(v) for k, v in before.items()} or
                info["active"] != fingerprint(dump(affected(db, app, target))) or
                db.execute("SELECT id FROM providers WHERE app_type=? AND is_current", (app,)).fetchall() != [(target,)]):
            fail(409, "switch_changed", "切换后配置又有改动，为避免覆盖，请先核对。")
        after = {k: b64decode(v) if v is not None else None for k, v in snap["before"].items()}
        if snap["created"]:
            db.execute("DELETE FROM providers WHERE id=? AND app_type=?", (target, app))
        for prior in snap["rows"]:
            require(db.execute("UPDATE providers SET is_current=? WHERE app_type=? AND id=?",
                               (prior["is_current"], app, prior["id"])).rowcount == 1, 409)
        require(affected(db, app, target) == snap["rows"], 409)
        del state["cc_backup"]
        self.publish(db, before, after, commit)

    def publish(self, db, before, after, commit):
        changed = []
        try:
            for k, data in after.items():
                require(read(self.files[k]) == before[k], 409)
                put(self.files[k], data)
                changed.append(k)
                require(read(self.files[k]) == data, 409)
            commit()
            db.commit()
        except Exception:
            db.rollback()
            for k in reversed(changed):
                put(self.files[k], before[k])
            raise
