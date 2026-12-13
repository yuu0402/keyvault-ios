"""The one way new keys enter the vault: dedup by key and address, back up, write, read back."""
from copy import deepcopy
import os
import secrets
import tempfile
from pathlib import Path

from v5_state import api_prefix, now, site
from v5_switch import put, read
from vault_data import MAX_ITEMS, MAX_STATE, VaultError, model_status, quota

# Anything derived from an earlier key/address pairing is stale once an address appears.
DERIVED = ("quota_v5", "quota_method", "history_unit", "balance_route", "unit_verified", "health",
           "probe", "probe_v5", "runs", "auth_style", "authorization", "fingerprints", "cooldown_until",
           "retry_at", "manual_after", "watch_at", "balance_events", "panel", "wallet", "usable", "stability", "size_limit")


def add_name(row, name):
    if name == row["label"] or name in row["note"].split("\n"):
        return
    note = (row["note"] + "\n" if row["note"] else "") + name
    if len(note) <= 2000:
        row["note"] = note


def place(url):
    return (site(dict(base_url=url)), api_prefix(dict(base_url=url))) if url else None


def upsert(items, line, tags):
    """Add or refresh one keyed line. The same key at the same address is one row.

    A line without an address joins whichever row already holds its key, and a
    stored row without an address takes the one a later line brings.
    """
    name, url, key = line["name"], line["url"], line["key"]
    same = [r for r in items.values() if r["kind"] == "api_key" and r["key"] == key
            and (not url or not r["base_url"] or place(r["base_url"]) == place(url))]
    row = next((r for r in same if place(r["base_url"]) == place(url)), same[0] if same else None)
    before = deepcopy(row)
    if row is None:
        if len(items) >= MAX_ITEMS:
            raise VaultError("钥匙库已满")
        ident = secrets.token_hex(16)
        row = items[ident] = dict(id=ident, kind="api_key", label=name, provider=line["provider"],
            base_url=url, key=key, models=[], models_status=model_status(), quota=quota(),
            source="v5", egress=None, tags=[], note="", created_at=now())
        line["result"] = "新增"
    else:
        line["result"] = "已存在"
        if url and not row["base_url"]:
            line["reason"] = "库里同一把钥匙原来没有地址，已补上"
            if name != row["label"]:
                add_name(row, "原名：" + row["label"])
            row.update(label=name, base_url=url, provider=line["provider"], models=[],
                       models_status=model_status(), quota=quota(), egress=None)
            for field in DERIVED:
                row.pop(field, None)
            line["filled"] = True
        elif row["label"] != name:
            line["reason"] = "与「%s」同地址同钥匙，只存一份" % row["label"]
    # Importing is the owner's explicit approval to query this key.
    row["source"] = "v5"
    row["tags"] = list(dict.fromkeys(row.get("tags", []) + tags))[:24]
    row.setdefault("note", "")
    if not line.get("generic"):
        add_name(row, name)
    if row != before:
        row["updated_at"] = now()
    line["id"] = row["id"]
    return row


def backup(store, raw):
    folder = Path(tempfile.mkdtemp(prefix="ExampleVault-before-import-", dir=store.path.parent))
    path = folder / "vault.bin"
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(raw)
        stream.flush()
        os.fsync(stream.fileno())
    if path.read_bytes() != raw:
        raise VaultError("备份验证失败")
    return path


def commit(store, fd, vid, updated):
    """Back up, write and read back. A failed write puts the previous bytes back."""
    dest = store.path / "vault.bin"
    raw = read(dest, MAX_STATE + 128)
    saved = backup(store, raw)
    try:
        store.save(fd, vid, updated)
        if store.load(fd) != (vid, updated):
            raise VaultError("回读不一致")
    except Exception:
        put(dest, raw)
        if dest.read_bytes() != raw:
            raise VaultError("写入失败且未能自动恢复，请用备份恢复：" + str(saved)) from None
        raise VaultError("写入失败，钥匙库已恢复原样；备份在 " + str(saved)) from None
    return saved
