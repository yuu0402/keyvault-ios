"""Encrypted state and explicitly selected import records."""
import contextlib
import fcntl
import json
import os
import re
import secrets
import stat
import subprocess
from pathlib import Path
from urllib.parse import urlsplit

MAX_STATE = 4 * 1024 * 1024
MAX_ITEMS = 512
MAX_DEVICES = 64
MAGIC = b"MV1:"
ID = re.compile(r"[a-f0-9]{32}")
PROVIDER = re.compile(r"[a-z0-9][a-z0-9_-]{0,39}")
KEY = re.compile(r"[A-Za-z0-9_./+=~:-]{12,512}")
LABEL_DNS = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:/@+-]{0,127}")
OFFICIAL = {
    "openai": "https://api.openai.com",
    "anthropic": "https://api.anthropic.com",
}
ALIASES = {"gpt": "openai", "openai-compatible": "openai", "claude": "anthropic"}
PROVIDERS = frozenset({"openai", "anthropic", "new-api", "codex", "other"})
DEVICE_VALUE = re.compile(r"dv1_[0-9a-f]{32}\.[A-Za-z0-9_-]{43}", re.IGNORECASE)


class VaultError(Exception):
    """Safe constant diagnostic (never contains input or a subprocess error)."""


def strict_json(raw):
    def pairs(entries):
        d = {}
        for key, value in entries:
            if key in d:
                raise ValueError
            d[key] = value
        return d

    def invalid(_):
        raise ValueError

    return json.loads(raw.decode("utf-8"), object_pairs_hook=pairs, parse_constant=invalid)


def quota(state="unknown", display="未知"):
    return {"state": state, "display": display}


class PublicFields:
    def __init__(self, items, extra=()):
        self.secrets = tuple({value.casefold() for row in (*items, *extra)
                              for value in (row.get("key"), row.get("balance_token")) if value})

    def safe(self, value):
        folded = value.casefold()
        return not DEVICE_VALUE.search(value) and not any(key in folded for key in self.secrets)

    def clean(self, value, default=""):
        return value if self.safe(value) else default


def model_status(state="unchecked", last_success_at=None, last_attempt_at=None):
    return dict(state=state, last_success_at=last_success_at, last_attempt_at=last_attempt_at)


def public(item, privacy):
    if not privacy.safe(item["id"]):
        return None
    clean = privacy.clean
    key = item.get("key")
    masked = (key[:4] + "…" + key[-4:]) if key and len(key) >= 16 else "****" if key else ""
    models = [value for value in item["models"] if privacy.safe(value)]
    state = item.get("models_status", model_status("unknown") if item["models"] else model_status()).copy()
    if len(models) != len(item["models"]) and state["state"] != "unknown":
        state["state"] = "partial" if models else "unknown"
    for name in ("last_success_at", "last_attempt_at"):
        state[name] = clean(state[name], None) if state[name] else None
    current = item["quota"]
    current_quota = (quota(current["state"], current["display"]) if privacy.safe(current["display"])
                     else quota())
    prior = current.get("last_success")
    if prior and privacy.safe(prior["display"]) and privacy.safe(prior["at"]):
        current_quota["last_success"] = {"at": prior["at"], "display": prior["display"]}
    provider = item["provider"] if item["provider"] in PROVIDERS else "other"
    view = dict(id=item["id"], label=clean(item["label"]), provider=provider,
                base_url=clean(item["base_url"]), masked_key=clean(masked), models=models,
                models_status=state, quota=current_quota, kind=clean(item["kind"], "account"))
    account = item.get("account_status")
    if item["kind"] == "account" and isinstance(account, dict) and account.get("state") in (
            "signed_in", "signed_out", "unknown"):
        view["account_status"] = {"state": account["state"], "expires_at": None}
    evidence = item.get("probe")
    if (isinstance(evidence, dict) and evidence.get("state") in ("符合", "可疑", "证据不足") and
            all(isinstance(evidence.get(k), str) and privacy.safe(evidence[k])
                for k in ("state", "why", "at"))):
        view["probe"] = {k: evidence[k] for k in ("state", "why", "at")}
        for field in ("input_tokens", "output_tokens", "latency_ms"):
            if type(evidence.get(field)) is int and 0 <= evidence[field] <= 60_000:
                view["probe"][field] = evidence[field]
    return view


def label(value):
    if not isinstance(value, str) or not (1 <= len(value.strip()) <= 100):
        raise VaultError("标签无效")
    if not all(c.isprintable() for c in value):
        raise VaultError("标签无效")
    return value.strip()


def base_url(value, provider):
    # Deliberately supports only conventional roots and /v1, not arbitrary path prefixes.
    if (not isinstance(value, str) or not 1 <= len(value) <= 267 or
            not re.fullmatch(r"[A-Za-z0-9:/.-]+", value)):
        raise VaultError("只接受 HTTPS DNS 主机，路径限根或 /v1")
    parts = urlsplit(value)
    host = parts.hostname or ""
    labels = host.split(".")
    if (parts.scheme != "https" or parts.netloc.lower() not in (host, host + ":443") or
            len(host) > 253 or len(labels) < 2 or not all(map(LABEL_DNS.fullmatch, labels)) or
            not re.fullmatch(r"[a-z][a-z0-9-]*", labels[-1]) or
            re.fullmatch(r"0x[0-9a-f]+", labels[-1]) or
            host.endswith((".local", ".localhost", ".internal", ".home", ".arpa", ".onion")) or
            parts.path not in ("", "/", "/v1", "/v1/")):
        raise VaultError("只接受 HTTPS DNS 主机，路径限根或 /v1")
    root = "https://" + host
    if provider in ("openai", "new-api"):
        return root + "/v1"
    if provider == "anthropic":
        return root
    return root + ("/v1" if parts.path.startswith("/v1") else "")


def origin(url):
    return url.removesuffix("/v1")


def api_key(value):
    if (not isinstance(value, str) or not KEY.fullmatch(value) or
            value.lower().startswith(("eyj", "sk-ant-oat", "sk-ant-ort", "sk-ant-sid", "sess-",
                                      "session-", "oauth-", "refresh-", "proxy_managed", "dv1_"))):
        raise VaultError("无效 API key；不支持会话、OAuth 或代理占位符")
    return value


def item_from_record(record, *, allow_pending=False):
    if not isinstance(record, dict):
        raise VaultError("导入记录必须是对象")
    kind = record.get("kind", "api_key")
    fields = {"label", "provider", "base_url", "kind"}
    if kind == "api_key":
        fields.add("api_key")
    if kind not in ("api_key", "account") or set(record) - fields:
        raise VaultError("导入字段不受支持")
    name = label(record.get("label"))
    provider = record.get("provider")
    if not isinstance(provider, str) or not PROVIDER.fullmatch(provider.strip().lower()):
        raise VaultError("服务商无效")
    provider = provider.strip().lower()
    provider = ALIASES.get(provider, provider)
    if provider not in PROVIDERS:
        raise VaultError("服务商标识不受支持；未知类型请使用 other")
    key = api_key(record.get("api_key")) if kind == "api_key" else None
    # No guessed origin for API keys, including keys extracted from a CC Switch record.
    raw_url = record.get("base_url")
    url = ("" if key and allow_pending and raw_url is None else
           base_url(raw_url, provider) if key or "base_url" in record else "")
    if key and (key in name or key in url):
        raise VaultError("标签或 URL 包含 API key")
    return dict(id=secrets.token_hex(16), label=name, provider=provider, base_url=url,
                kind=kind, key=key, models=[], models_status=model_status() if key else
                model_status("unsupported"), quota=quota() if key else
                quota("unsupported", "账号仅作标签；未接入官方授权"),
                source="export", egress=None)


def cc_switch(record, app):
    if not isinstance(record, dict) or not isinstance(record.get("settingsConfig"), dict):
        raise VaultError("仅支持明确选择的 CC Switch 单条供应商记录")
    settings = record["settingsConfig"]
    if app == "claude":
        env = settings.get("env")
        if not isinstance(env, dict):
            raise VaultError("没有明确 API key 字段")
        key = env.get("ANTHROPIC_API_KEY")
        url = env.get("ANTHROPIC_BASE_URL")
        provider = "anthropic"
    else:
        auth = settings.get("auth")
        config = settings.get("config")
        if not isinstance(auth, dict) or not isinstance(config, str):
            raise VaultError("没有明确 API key 字段或 URL")
        # Python 3.9 has no tomllib. Accept only one simple literal base_url;
        # no multiline strings or quoted-key/inline-table ambiguities.
        if any(x in config for x in ('"""', "'''", "\\", "{", "}")):
            raise VaultError("复杂 TOML 请转为结构化导出")
        candidates = [line for line in config.splitlines()
                      if "base_url" in line.partition("#")[0]]
        assignment = (re.fullmatch(r"""\s*base_url\s*=\s*(["'])([^"']+)\1\s*(?:#.*)?""",
                                   candidates[0]) if len(candidates) == 1 else None)
        if not assignment:
            raise VaultError("需要唯一明确的 base_url；否则请转为结构化导出")
        key, url, provider = auth.get("OPENAI_API_KEY"), assignment[2], "openai"
    result = item_from_record(dict(label=record.get("name"), provider=provider,
                                   base_url=url, api_key=key))
    result["source"] = "cc-switch:" + app
    return result


def read_limited(fd, limit):
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise VaultError("只能读取普通文件")
        body = stream.read(limit + 1)
    if len(body) > limit:
        raise VaultError("文件超过大小限制")
    return body


def import_file(path, source):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    doc = strict_json(read_limited(fd, 1024 * 1024))
    if source in ("claude", "codex"):
        return [cc_switch(doc, source)]
    if not isinstance(doc, dict) or set(doc) != {"items"} or not isinstance(doc["items"], list):
        raise VaultError("结构化导出的根必须是 items 数组包装")
    if not 1 <= len(doc["items"]) <= MAX_ITEMS:
        raise VaultError("导入条数无效")
    return [item_from_record(row) for row in doc["items"]]


def dedup(item):
    if item["kind"] == "account":
        return ("account", item["provider"], item["base_url"], item["label"].casefold())
    return ("api_key", item["provider"], item["base_url"], item["key"])


class KeychainCodec:
    def __init__(self, helper):
        self.helper = str(helper)

    def __call__(self, action, vault_id, payload):
        try:
            result = subprocess.run([self.helper, action], input=MAGIC + vault_id + payload,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                    env={"PATH": "/usr/bin:/bin"}, timeout=10, check=True)
        except (OSError, subprocess.SubprocessError):
            raise VaultError("CryptoKit / Keychain 操作失败") from None
        return result.stdout


class Store:
    def __init__(self, path, codec):
        self.path = Path(path)
        self.codec = codec

    @staticmethod
    def _private(st, mode, regular):
        valid_type = stat.S_ISREG if regular else stat.S_ISDIR
        if (not valid_type(st.st_mode) or st.st_uid != os.geteuid() or
                stat.S_IMODE(st.st_mode) != mode or (regular and st.st_nlink != 1)):
            raise VaultError("库权限、归属或文件类型无效")

    @contextlib.contextmanager
    def locked(self, initialize=False):
        if initialize:
            self.path.mkdir(mode=0o700, exist_ok=True)
        directory = os.open(self.path, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY)
        try:
            self._private(os.fstat(directory), 0o700, False)
            flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
            lock = os.open("lock", flags | (os.O_CREAT if initialize else 0),
                           0o600, dir_fd=directory)
            try:
                self._private(os.fstat(lock), 0o600, True)
                fcntl.flock(lock, fcntl.LOCK_EX)
                yield directory
            finally:
                os.close(lock)
        finally:
            os.close(directory)

    def init(self):
        with self.locked(True) as fd:
            try:
                os.stat("vault.bin", dir_fd=fd, follow_symlinks=False)
            except FileNotFoundError:
                self.save(fd, secrets.token_hex(16).encode("ascii"),
                          {"version": 1, "items": {}, "devices": {}}, "init")
            else:
                raise VaultError("库已存在；拒绝覆盖")

    def load(self, directory):
        fd = os.open("vault.bin", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        try:
            self._private(os.fstat(fd), 0o600, True)
            blob = read_limited(os.dup(fd), MAX_STATE + 128)
        finally:
            os.close(fd)
        vault_id = blob[len(MAGIC):len(MAGIC) + 32]
        if (not blob.startswith(MAGIC) or len(blob) < len(MAGIC) + 32 + 28 or
                not re.fullmatch(b"[a-f0-9]{32}", vault_id)):
            raise VaultError("密文格式无效")
        state = strict_json(self.codec("open", vault_id, blob[len(MAGIC) + 32:]))
        if (not isinstance(state, dict) or state.get("version") != 1 or
                not isinstance(state.get("items"), dict) or
                not isinstance(state.get("devices"), dict)):
            raise VaultError("库版本或格式无效")
        return vault_id, state

    def save(self, directory, vault_id, state, action="seal", before_replace=lambda: None):
        plaintext = json.dumps(state, ensure_ascii=True, allow_nan=False,
                               separators=(",", ":")).encode("ascii")
        if len(plaintext) > MAX_STATE:
            raise VaultError("库超过大小限制")
        encrypted = self.codec(action, vault_id, plaintext)
        if not 28 <= len(encrypted) <= MAX_STATE + 28:
            raise VaultError("加密输出无效")
        temp = ".pending-" + secrets.token_hex(16)
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                     0o600, dir_fd=directory)
        try:
            with os.fdopen(fd, "wb") as stream:
                stream.write(MAGIC + vault_id + encrypted)
                stream.flush()
                os.fsync(stream.fileno())
            before_replace()
            os.replace(temp, "vault.bin", src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            try:
                os.unlink(temp, dir_fd=directory)
            except FileNotFoundError:
                pass
