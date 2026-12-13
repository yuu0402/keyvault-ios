"""Loopback-only disposable simulator fixture. No real provider, Keychain or SSH adapter."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
import secrets
import sqlite3
import tempfile

from vault import provision
from vault_data import Store, VaultError, item_from_record
from v5_api import Service
from v5_checks import ABILITY, FIXED, TOKEN, Call, check
from v5_sources import sync
from v5_state import alerts, edit, now, upgrade
from v5_switch import Switch
from vault_upstream import RefreshGuard


class DemoReader:
    def __init__(self):
        self.files = {"demo-west": b"demo text A", "demo-east": b"demo text B"}

    def hosts(self):
        return sorted(self.files)

    def read(self, alias, path, guard):
        return self.files[alias]


def fake(row, path, payload, guard):
    guard.check()
    host = row["base_url"]
    if "offline." in host:
        raise OSError
    if "rejected." in host:
        return 401, {}
    if path.endswith("/models"):
        return 200, {"data": [{"id": "claude-haiku-4-5" if row["provider"] == "anthropic" else "gpt-4.1-mini"}]}
    if path == TOKEN and "unsupported." not in host:
        left = 4 if "low." in host else 71
        return 200, dict(code=True, data=dict(unlimited_quota=False, total_available=left,
                                              total_used=100-left, total_granted=100))
    if payload is None:
        return 404, {}
    prompt, model = payload["messages"][0]["content"], payload["model"]
    reply = {FIXED[0]: "7", ABILITY[0]: "328"}.get(prompt, "模拟回复：" + prompt[:160])
    if "Oscars" in prompt:
        reply = "Oppenheimer"
    if "Olympics" in prompt:
        reply = "Paris"
    if "FIFA" in prompt:
        reply = "Argentina"
    if "UEFA" in prompt:
        reply = "Spain"
    if "swapped." in host:
        model, reply = "different-model", "0"
    elif "suspect." in host and prompt == ABILITY[0]:
        reply = "99"
    if path.endswith("/messages"):
        return 200, dict(model=model, content=[dict(type="text", text=reply)], stop_reason="end_turn",
                         usage=dict(input_tokens=22, output_tokens=4))
    return 200, dict(model=model, choices=[dict(message=dict(content=reply), finish_reason="stop")],
                     usage=dict(prompt_tokens=22, completion_tokens=4))


def build(root):
    root = root.absolute()
    if (root.is_symlink() or root.resolve().is_relative_to(Path.home().resolve())
            or not any(root.resolve().is_relative_to(p) for p in
                       (Path("/tmp").resolve(), Path("/var/folders").resolve(), Path("/var/tmp").resolve()))):
        raise VaultError("只允许临时目录")
    root.mkdir(mode=0o700, exist_ok=True)
    folder = Path(tempfile.mkdtemp(dir=root, prefix="example-demo-"))
    store = Store(folder / "fixture", lambda action, vid, data: data)
    store.init()
    cc = folder / "cc"
    cc.mkdir(mode=0o700)
    db = sqlite3.connect(cc / "cc-switch.db")
    db.execute("CREATE TABLE providers(id TEXT, app_type TEXT, name TEXT, settings_config TEXT,"
               "is_current INTEGER DEFAULT 0, PRIMARY KEY(id, app_type))")
    db.commit()
    db.close()
    switch = Switch(cc, folder / "claude.json", folder / "codex.toml", folder / "backups", store.codec)
    reader = DemoReader()
    with store.locked() as fd:
        vid, state = store.load(fd)
        _, token = provision(state, "模拟手机")
        upgrade(state)
        state["daily_date"] = datetime.now().date().isoformat()
        state["settings"]["mac_notify"] = False
        for i, (host, name) in enumerate((("good", "日常主力"), ("low", "快用完了"), ("unsupported", "备用"),
                                          ("", "待补地址"), ("suspect", "需要核对"), ("swapped", "型号不符"),
                                          ("claude", "Claude 主力"))):
            provider = "anthropic" if host == "claude" else "openai"
            row = edit(state, dict(kind="api_key", provider=provider, label=name,
                                   base_url="https://" + host + ".example" if host else "",
                                   api_key="demo-" + secrets.token_hex(16), tags=["演示"], note="模拟数据"))
            guard = RefreshGuard(None, 20)
            check(row, Call(row, fake, guard), ["models", "quota", "probe"], None, lambda _: True)
            if not i:
                row["expires_at"] = (datetime.now(timezone.utc) + timedelta(days=5)).isoformat(timespec="seconds")
        account = item_from_record(dict(kind="account", provider="codex", label="本机账号"))
        account["account_status"] = {"state": "signed_in", "expires_at": None}
        state["items"][account["id"]] = account
        upgrade(state)
        for alias in reader.hosts():
            key = secrets.token_hex(16)
            src = dict(id=key, host=alias, label="演示来源 " + alias, path="/exports/demo.txt", item_id=None,
                       synced_at=None, changed_at=None, fingerprint="", size=0)
            sync(src, reader, guard)
            state["sources"][key] = src
        alerts(state, now())
        store.save(fd, vid, state)
    return Service(store, None, fake, switch, reader, lambda: None), token, folder


def serve_dev(root, port, server, log):
    api, token, folder = build(root)
    with server(port, api, log(folder / "logs")) as httpd:
        print(token, flush=True)
        api.start()
        try:
            httpd.serve_forever()
        finally:
            api.stop.set()
    return 0
