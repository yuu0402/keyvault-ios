#!/usr/bin/env python3
"""Mac Vault V1: loopback HTTP and local-only administration."""
import argparse
from collections import deque
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import resource
import secrets
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qsl

from vault_data import (ID, MAX_DEVICES, MAX_ITEMS, MODEL, KeychainCodec, PublicFields, strict_json,
                        Store, VaultError, dedup, import_file, label, model_status, origin, public, quota)
from vault_upstream import RefreshBusy, RefreshExpired, RefreshGuard, Transport, Upstream, adapter_allowed

HOST, PORT = "127.0.0.1", 8876
DEFAULT_DIR = Path.home() / "Library" / "Application Support" / "ExampleKeyVault"
HELPER = Path(__file__).resolve().parent / "vault-crypto"
REAL_VAULT_RELEASED = False  # No CLI/env override: requires independent deployment acceptance.
PAGE_SIZE, LIST_BYTES, REFRESH_BYTES = 12, 1024 * 1024, 96 * 1024
BEARER = re.compile(r"(?i:Bearer) dv1_([0-9a-f]{32})\.([A-Za-z0-9_-]{43})")
ACTION = re.compile(r"/v1/items/([a-f0-9]{32})/(refresh|reveal)")


class HttpError(Exception):
    def __init__(self, status):
        self.status = status


def digest(token):
    return hashlib.sha256(token.encode("ascii")).hexdigest()


def provision(state, name):
    if len(state["devices"]) >= MAX_DEVICES:
        raise VaultError("设备数已达上限")
    device = secrets.token_hex(16)
    token = "dv1_" + device + "." + secrets.token_urlsafe(32)
    state["devices"][device] = {"label": label(name), "sha256": digest(token)}
    return device, token


def require_device(state, authorization):
    match = BEARER.fullmatch(authorization)
    if match is None:
        raise HttpError(401)
    device = state["devices"].get(match[1])
    candidate = digest(authorization.split(" ", 1)[1])
    expected = device["sha256"] if device else "0" * 64
    if not hmac.compare_digest(candidate, expected) or device is None:
        raise HttpError(401)
    return match[1]


class Rate:
    def __init__(self, local_limit, total_limit):
        self.local_limit, self.total_limit = local_limit, total_limit
        self.history = deque()

    def spend(self, device):
        now = time.monotonic()
        while self.history and self.history[0][0] <= now - 60:
            self.history.popleft()
        if len(self.history) >= self.total_limit or sum(d == device for _, d in self.history) >= self.local_limit:
            raise HttpError(429)
        self.history.append((now, device))


class API:
    def __init__(self, store, upstream):
        self.store, self.upstream = store, upstream
        self.reveals, self.refreshes = Rate(3, 10), Rate(6, 18)

    def call(self, method, target, authorization):
        with self.store.locked() as fd:
            vault_id, state = self.store.load(fd)
            device = require_device(state, authorization)
            path, delimiter, query = target.partition("?")
            privacy = PublicFields(state["items"].values())
            if method == "GET" and path == "/v1/items":
                return list_items(state["items"], privacy, query if delimiter else None)
            action = ACTION.fullmatch(path)
            if method in ("GET", "POST") and (not action or method != "POST" or delimiter):
                raise HttpError(404)
            if method not in ("GET", "POST"):
                raise HttpError(405)
            row = state["items"].get(action[1])
            if row is None:
                raise HttpError(404)
            view = public(row, privacy)
            if view is None:
                raise HttpError(404)
            if action[2] == "reveal":
                if row["kind"] != "api_key" or not privacy.safe(row["base_url"]):
                    raise HttpError(409)
                self.reveals.spend(device)
                if getattr(self, "record_usage", False):
                    row["last_used_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
                    self.store.save(fd, vault_id, state)
                return {"api_key": row["key"], "base_url": row["base_url"]}
            if self.upstream is None or row["kind"] != "api_key" or not row["egress"]:
                return bounded({"item": view}, REFRESH_BYTES)
            self.refreshes.spend(device)

        def confirm(fd, metadata=()):
            current_id, stored = self.store.load(fd)
            require_device(stored, authorization)
            current = stored["items"].get(action[1])
            if current_id != vault_id or current is None:
                raise HttpError(404)
            if any(current[k] != row[k] for k in ("egress", "key", "base_url", "provider", "kind")):
                raise HttpError(409)
            current_privacy = PublicFields(stored["items"].values())
            if not all(current_privacy.safe(value) for value in (*metadata, row["id"], row["base_url"])):
                raise HttpError(409)
            return stored, current, current_privacy

        @contextmanager
        def authorize(metadata):
            # Keep the lock only through the short credential send, never DNS/TLS/response.
            try:
                with self.store.locked() as fd:
                    confirm(fd, metadata)
                    yield
            except VaultError:
                raise HttpError(503) from None

        guard = RefreshGuard(authorize, self.upstream.timeout, self.upstream.clock)
        try:
            model_result, current_quota = self.upstream.refresh(row, guard, privacy.safe)
            with self.store.locked() as fd:
                guard.check()
                stored, current, current_privacy = confirm(fd)
                guard.check()
                update_results(current, model_result, current_quota, current_privacy)
                response = bounded({"item": public(current, current_privacy)}, REFRESH_BYTES)
                self.store.save(fd, vault_id, stored, before_replace=guard.check)
                return response
        except RefreshExpired:
            raise HttpError(504) from None
        except RefreshBusy:
            raise HttpError(503) from None
        finally:
            guard.cancelled.set()


def encoded(data):
    return json.dumps(data, ensure_ascii=True, separators=(",", ":")).encode("ascii")


def bounded(data, ceiling):
    if len(encoded(data)) > ceiling:
        raise HttpError(503)
    return data


def list_items(items, privacy, query):
    model, cursor = None, None
    if query is not None:
        try:
            pairs = parse_qsl(query, keep_blank_values=True, strict_parsing=True,
                              max_num_fields=2, errors="strict")
        except ValueError:
            raise HttpError(400) from None
        params = dict(pairs)
        if not params or len(params) != len(pairs) or params.keys() - {"model", "cursor"}:
            raise HttpError(400)
        if "model" in params:
            if not MODEL.fullmatch(params["model"]):
                raise HttpError(400)
            model = params["model"].casefold()
        cursor = params.get("cursor")

    def matches(row):
        return model is None or any(value.casefold() == model and privacy.safe(value)
                                    for value in row["models"])

    if cursor is not None and (not ID.fullmatch(cursor) or cursor not in items or
                               not privacy.safe(cursor) or not matches(items[cursor])):
        raise HttpError(400)
    page = []
    for item_id in sorted(items):
        if (cursor is not None and item_id <= cursor) or not matches(items[item_id]):
            continue
        view = public(items[item_id], privacy)
        if view is not None:
            page.append(view)
        if len(page) > PAGE_SIZE:
            break
    end = page[PAGE_SIZE - 1]["id"] if len(page) > PAGE_SIZE else None
    return bounded({"items": page[:PAGE_SIZE], "next_cursor": end}, LIST_BYTES)


def update_results(row, models, updated_quota, privacy):
    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    state, candidate = models
    safe_models = [value for value in candidate if privacy.safe(value)]
    if len(safe_models) != len(candidate):
        state = "partial"
    previous = row.get("models_status", {})
    last = previous.get("last_success_at")
    if state in ("available", "empty", "partial"):
        row["models"] = safe_models
        last = now
    elif state == "unsupported":
        row["models"] = []
        last = None
    row["models_status"] = model_status(state, last, now)
    if not privacy.safe(updated_quota["display"]):
        updated_quota = quota()
    if updated_quota["state"] == "available":
        updated_quota["last_success"] = {"at": now, "display": updated_quota["display"]}
    elif updated_quota["state"] == "unknown" and row["quota"].get("last_success"):
        updated_quota["last_success"] = row["quota"]["last_success"]
    row["quota"] = updated_quota


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "MacVault/1"
    sys_version = ""
    messages = {
        400: "bad_request", 401: "unauthorized", 403: "forbidden",
        404: "not_found", 405: "method_not_allowed", 409: "not_available",
        414: "uri_too_long", 417: "expectation_failed", 429: "rate_limit",
        422: "upstream_rejected", 502: "upstream_unavailable",
        431: "headers_too_large", 503: "vault_unavailable", 504: "refresh_expired", 505: "http_version",
    }
    explanations = {400: "填写的内容不对，请检查后再试。", 401: "手机授权无效，请检查配对码。",
                    403: "不接受从这个地址发来的请求。", 404: "找不到这条记录或操作。",
                    409: "当前状态不允许这样操作。", 422: "服务商拒绝了请求，请检查密钥。",
                    429: "操作太频繁，请稍后再试。", 502: "服务暂时连不上。",
                    503: "钥匙库暂时打不开。", 504: "等待时间太长，请稍后再试。"}

    def log_message(self, *args):
        pass

    def send_error(self, code, message=None, explain=None):
        # Parser errors may embed request lines in the default response/log implementation.
        self.request_version = "HTTP/1.1"
        data = {"error": self.messages.get(code, "request_failed")}
        if getattr(self, "path", "").startswith("/v2/"):
            data["message"] = self.explanations.get(code, "请求格式不正确。")
        self.respond(code, data)

    def respond(self, status, data):
        raw = encoded(data)
        self.close_connection = True
        self.send_response_only(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Pragma", "no-cache")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Connection", "close")
        if status == 401:
            self.send_header("WWW-Authenticate", "Bearer")
        if status == 429:
            self.send_header("Retry-After", str(getattr(self, "retry", 60)))
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def handle_expect_100(self):
        self.send_error(417)
        return False

    def dispatch(self):
        try:
            if self.headers.get_all("Host") != [f"{self.server.server_address[0]}:{self.server.server_port}"]:
                raise HttpError(403)
            if self.headers.get_all("Origin") is not None:
                raise HttpError(403)
            v2 = self.path.startswith("/v2/")
            post = v2 and self.command == "POST"
            lengths = self.headers.get_all("Content-Length")
            if (self.headers.get_all("Transfer-Encoding") is not None or
                    (not post and lengths not in (None, ["0"])) or
                    self.headers.get_all("Expect") is not None):
                raise HttpError(400)
            auth = self.headers.get_all("Authorization")
            if len(self.path) > 2048 or not re.fullmatch(r"/[!-~]*", self.path) or "#" in self.path or \
                    self.requestline.split()[1].startswith("//"):
                raise HttpError(400)
            if not auth or len(auth) != 1 or not BEARER.fullmatch(auth[0]):
                raise HttpError(401)
            body = {}
            if post:
                types = self.headers.get_all("Content-Type", [])
                if (not lengths or len(lengths) != 1 or not re.fullmatch("[0-9]{1,5}", lengths[0])
                        or not 0 < int(lengths[0]) <= 65536 or len(types) != 1
                        or not re.fullmatch(r'application/json(?:\s*;\s*charset=(?:utf-8|"utf-8"))?', types[0], re.I)
                        or self.headers.get_all("Content-Encoding")):
                    raise HttpError(400)
                try:
                    raw = self.rfile.read(int(lengths[0]))
                    body = strict_json(raw)
                    if len(raw) != int(lengths[0]) or not isinstance(body, dict):
                        raise ValueError
                    json.dumps(body, allow_nan=False, ensure_ascii=False).encode()
                except (OSError, ValueError, RecursionError):
                    raise HttpError(400) from None
            data = self.server.api.call(self.command, self.path, auth[0], *([body] if v2 else []))
        except HttpError as error:
            self.retry = getattr(error, "retry", 60)
            if getattr(error, "detail", None) and self.path.startswith("/v2/"):
                self.respond(error.status, {"error": error.code, "message": error.detail})
            else:
                self.send_error(error.status)
        except Exception:
            self.send_error(503)
        else:
            self.respond(200, data)

    def __getattr__(self, name):
        # Enforce the same boundary for every method, including OPTIONS and HEAD.
        if name.startswith("do_"):
            return self.dispatch
        raise AttributeError(name)


class Server(HTTPServer):
    def __init__(self, port, api, *, bind_address=HOST):
        self.api = api
        super().__init__((bind_address, port), Handler)

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(3)
        return sock, addr

    def handle_error(self, request, client_address):
        pass


def staged_import(store, rows, tty):
    with store.locked() as fd:
        original_id, state = store.load(fd)
    privacy = PublicFields(state["items"].values(), rows)

    def check_metadata(pending, guard):
        if any(not guard.safe(row[field]) for row in pending
               for field in ("id", "label", "provider", "base_url", "source", "kind")):
            raise VaultError("导入公开字段包含库内凭据；未导入")

    check_metadata(rows, privacy)
    existing = {dedup(item) for item in state["items"].values()}
    pending = []
    for row in rows:
        identity = dedup(row)
        if identity not in existing:
            pending.append(row)
            existing.add(identity)
    for row in pending:
        preview = public(row, privacy)
        tty.write(json.dumps({k: preview[k] for k in ("label", "provider", "base_url",
                                                       "masked_key", "kind")}, ensure_ascii=False) + "\n")
    tty.write(f"待导入 {len(pending)} 条，重复 {len(rows) - len(pending)} 条。\n")
    if not pending:
        return 0
    tty.write("键入 IMPORT 确认（其他输入取消）：")
    tty.flush()
    if tty.readline(32).rstrip("\r\n") != "IMPORT":
        return 0
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        if vault_id != original_id:
            raise VaultError("预览后库发生替换；未导入")
        check_metadata(pending, PublicFields(state["items"].values(), pending))
        existing = {dedup(item) for item in state["items"].values()}
        pending = [item for item in pending if dedup(item) not in existing]
        if len(state["items"]) + len(pending) > MAX_ITEMS:
            raise VaultError("条目数已达上限")
        state["items"].update({item["id"]: item for item in pending})
        if pending:
            store.save(fd, vault_id, state)
    return len(pending)


@contextmanager
def open_tty():
    # r+ on a non-seekable terminal is not supported by BufferedRandom.
    with open("/dev/tty", "r", encoding="utf-8") as reader, \
            open("/dev/tty", "w", encoding="utf-8", buffering=1) as writer:
        class Terminal:
            readline = reader.readline
            write = writer.write
            flush = writer.flush

        yield Terminal()


def admin(args, store):
    cmd = args.command
    if cmd == "init":
        store.init()
        print("空库已初始化")
        return
    if cmd == "import":
        # Open the TTY before touching the user-selected import file.
        with open_tty() as tty:
            count = staged_import(store, import_file(args.file, args.format), tty)
        print(f"导入 {count} 条")
        return
    if cmd == "serve":
        if any(var in os.environ for var in ("SSL_CERT_FILE", "SSL_CERT_DIR")):
            raise VaultError("启动服务前请移除 SSL_CERT_FILE / SSL_CERT_DIR 覆盖")
        with store.locked() as fd:
            store.load(fd)
        with Server(args.port, API(store, Upstream(Transport()))) as srv:
            print(f"Mac Vault: http://{HOST}:{srv.server_port}", flush=True)
            srv.serve_forever()
        return

    if cmd == "add-device":
        # Browser, redirected output and command substitution cannot receive the token.
        with open_tty() as tty:
            with store.locked() as fd:
                vault_id, state = store.load(fd)
                device, token = provision(state, args.label)
                store.save(fd, vault_id, state)
            tty.write(f"设备 ID：{device}\nBearer（仅此一次）：{token}\n")
        return

    with store.locked() as fd:
        vault_id, state = store.load(fd)
        if cmd == "devices":
            privacy = PublicFields(state["items"].values())
            print(json.dumps([{"id": key, "label": privacy.clean(row["label"])} for key, row in
                              state["devices"].items() if privacy.safe(key)], ensure_ascii=True))
            return
        if cmd == "items":
            privacy = PublicFields(state["items"].values())
            views = []
            for row in state["items"].values():
                view = public(row, privacy)
                if view is not None:
                    route = row["egress"]
                    if route and not all(privacy.safe(route[key]) for key in ("origin", "adapter")):
                        route = None
                    view.update(source=privacy.clean(row["source"]), egress=(
                        {"origin": route["origin"], "adapter": route["adapter"]} if route else None))
                    views.append(view)
            print(json.dumps(views, ensure_ascii=True))
            return
        if not ID.fullmatch(args.id):
            raise VaultError("ID 格式无效")
        if cmd == "revoke-device":
            if state["devices"].pop(args.id, None) is None:
                raise VaultError("设备不存在")
        else:
            row = state["items"].get(args.id)
            if not row or row["kind"] != "api_key":
                raise VaultError("API key 条目不存在")
            if cmd == "approve-egress":
                root = origin(row["base_url"])
                privacy = PublicFields(state["items"].values())
                if (args.origin != root or not adapter_allowed(row["provider"], root, args.adapter) or
                        not all(privacy.safe(meta) for meta in (root, row["id"]))):
                    raise VaultError("只允许为该条目显式确认其规范化 origin 和受支持适配器")
                row["egress"] = {"origin": root, "adapter": args.adapter,
                                 "generation": secrets.token_hex(16)}
            else:
                row["egress"] = None
            row.update(models=[], models_status=model_status(), quota=quota())
        store.save(fd, vault_id, state)
    print("本地设置已更新")


def port_number(raw):
    value = int(raw)
    if not 1 <= value <= 65535:
        raise argparse.ArgumentTypeError("端口超出范围")
    return value


class LocalArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's default error can echo an accidentally pasted positional/option value.
        self.exit(2, "本地命令参数无效；请查看 --help\n")


def main():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    parser = LocalArgumentParser(description=__doc__)
    parser.add_argument("--vault-dir", type=Path, default=DEFAULT_DIR,
                        help="私有库目录；其父目录必须已存在")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("init")
    run = sub.add_parser("serve")
    run.add_argument("--port", type=port_number, default=PORT, metavar="1..65535")
    sub.add_parser("items")
    sub.add_parser("devices")
    device = sub.add_parser("add-device")
    device.add_argument("label", help="非敏感设备名")
    sub.add_parser("revoke-device").add_argument("id")
    imp = sub.add_parser("import")
    imp.add_argument("--format", choices=("export", "claude", "codex"), required=True)
    imp.add_argument("file", type=Path)
    approve = sub.add_parser("approve-egress")
    approve.add_argument("id")
    approve.add_argument("--origin", required=True)
    approve.add_argument("--adapter", required=True, choices=("openai", "anthropic", "new-api"))
    sub.add_parser("disable-egress").add_argument("id")
    args = parser.parse_args()
    if not REAL_VAULT_RELEASED:
        print("V1 真库部署闸门关闭：只允许运行隔离合成验证", file=sys.stderr)
        return 1
    if not HELPER.is_file():
        print("缺少 vault-crypto；请按 README 构建", file=sys.stderr)
        return 1
    try:
        admin(args, Store(args.vault_dir, KeychainCodec(HELPER)))
    except KeyboardInterrupt:
        return 130
    except VaultError as error:
        print(str(error), file=sys.stderr)
        return 1
    except Exception:
        print("本地操作失败；未输出敏感数据", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
