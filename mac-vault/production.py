#!/usr/bin/env python3
"""Mac production vault. Does not modify Tailscale, launchd or source configurations."""
import argparse
from collections import Counter
from datetime import date, datetime, timezone
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import resource
import re
import socket
from socketserver import TCPServer, ThreadingMixIn
import stat
import subprocess
import sys
import tempfile
import threading
import time

from live_ops import attempt, configure_outgoing, reserve_check, summary
from vault import ACTION, Handler, Server, LocalArgumentParser, admin, open_tty, port_number, provision, staged_import
from vault_data import ID, KeychainCodec, Store, VaultError, import_file
from vault_upstream import Transport, RefreshBusy, RefreshExpired
from v5_api import OnlineService, route
from v5_state import fail
from v5_checks import HTTPS
from v5_sources import ExportReader

ROOT = Path(__file__).resolve().parent
APP = Path.home() / "Library" / "Application Support" / "com.example.keyvault"
PORT = 8876
TAILSCALE = "/usr/local/bin/tailscale"
# RFC 6598 shared address space, not a host assignment.
SHARED_NETWORK = ipaddress.IPv4Network((bytes([100, 64, 0, 0]), 10))


def secure_dir(path):
    path.mkdir(mode=0o700, exist_ok=True)
    s = path.lstat()
    if not stat.S_ISDIR(s.st_mode) or s.st_uid != os.geteuid() or stat.S_IMODE(s.st_mode) != 0o700:
        raise VaultError("钥匙库目录必须为本用户的私有普通目录")


def tail_address():
    proc = subprocess.run((TAILSCALE, "ip", "-4"), check=True, capture_output=True, text=True, timeout=4)
    address = str(ipaddress.IPv4Address(proc.stdout.strip()))
    if address == str(ipaddress.IPv4Address(bytes([100, 100, 100, 100]))) or ipaddress.IPv4Address(address) not in SHARED_NETWORK:
        raise VaultError("未取得有效 Tailscale 本机地址")
    interfaces = subprocess.run(("/sbin/ifconfig", "-a"), check=True, capture_output=True,
                                text=True, timeout=4).stdout.splitlines()
    found = set()
    for line in interfaces:
        fields = line.split()
        if line and not line[0].isspace():
            name = fields[0].removesuffix(":")
        if len(fields) > 1 and fields[:2] == ["inet", address]:
            found.add(name)
    if len(found) != 1 or not next(iter(found)).startswith("utun"):
        raise VaultError("Tailscale 地址未绑定唯一隧道网卡")
    return address, socket.if_nametoindex(next(iter(found)))


LOG_DIR = Path.home() / "Library" / "Logs" / "ExampleKeyVault"
TAIL_HOST = os.environ.get("KEYVAULT_TAIL_HOST", "")  # Fail closed until explicitly configured.


class AccessLog:
    def __init__(self, folder):
        self.folder = folder
        self.lock = threading.Lock()
        self.day = None
        secure_dir(folder)
        self.rotate()

    def rotate(self):
        # Called even on idle days by the local server's service loop.
        today = datetime.now().date()
        if self.day == today:
            return
        with self.lock:
            for path in self.folder.glob("access-????-??-??.log"):
                try:
                    day = date.fromisoformat(path.name[7:-4])
                except ValueError:
                    continue
                if (today - day).days >= 7 and path.is_file() and not path.is_symlink():
                    path.unlink(missing_ok=True)
            self.day = today

    def write(self, ip, target, status):
        # Never record arbitrary request text, query values, item IDs or headers.
        path = target.partition("?")[0]
        action = ACTION.fullmatch(path)
        template = ("/v1/items/:id/" + action[2] if action else
                    "/v1/items" if path == "/v1/items" else route(path))
        with self.lock:
            now = datetime.now().astimezone()
            path = self.folder / f"access-{now.date()}.log"
            flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
            fd = os.open(path, flags, 0o600)
            try:
                s = os.fstat(fd)
                if (stat.S_ISREG(s.st_mode) and s.st_uid == os.geteuid()
                        and stat.S_IMODE(s.st_mode) == 0o600 and s.st_nlink == 1):
                    line = f"{now.isoformat(timespec='seconds')} {ip} {template} {int(status)}\n"
                    os.write(fd, line.encode("ascii"))
            finally:
                os.close(fd)


class AccessHandler(Handler):
    def send_response_only(self, code, message=None):
        try:
            self.server.access.write(self.client_address[0], getattr(self, "path", ""), code)
        except OSError:
            pass  # A full log volume must not change an authorization decision.
        super().send_response_only(code, message)


class LoggedServer(ThreadingMixIn, Server):
    # HTTPServer alone serializes the phone's requests. Bound handler creation
    # before spawning, separately from the shared three upstream lanes.
    daemon_threads = True

    def process_request(self, request, client_address):
        if not self.slots.acquire(False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def __init__(self, port, api, access, address="127.0.0.1"):
        self.slots = threading.BoundedSemaphore(5)
        self.access = access
        super().__init__(port, api, bind_address=address)
        self.RequestHandlerClass = AccessHandler

    def server_bind(self):
        # HTTPServer would run getfqdn() on the tunnel IP. Keep the numeric Host.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    def service_actions(self):
        try:
            self.access.rotate()
        except OSError:
            pass

    def verify_request(self, request, client_address):
        return client_address[0] == "127.0.0.1"


class TailServer(LoggedServer):
    def __init__(self, address, index, port, api, access):
        if address != TAIL_HOST:
            raise VaultError("本机 Tailscale 地址与应用不符")
        self.index = index
        super().__init__(port, api, access, address)

    def server_bind(self):
        # Darwin IP_BOUND_IF: refuse to listen if the exact tunnel can't be enforced.
        self.socket.setsockopt(socket.IPPROTO_IP, 25, self.index)
        super().server_bind()

    def verify_request(self, request, client_address):
        return ipaddress.IPv4Address(client_address[0]) in SHARED_NETWORK


class Detached:
    """The vault has no link to CC Switch or any client configuration."""

    def status(self, state):
        idle = dict(current_name="", item_id=None)
        return dict(available=False, detail="", can_rollback=False, last_backup_at=None,
                    last_switch=None, claude=idle, codex=dict(idle))

    def operate(self, *args, **kwargs):
        fail(409, "removed", "余额助手已不再连接 CC Switch。")


def online_service(store):
    # Keep v1 refresh cached. All new requests go through the bounded v2 path.
    return OnlineService(store, None, HTTPS(diodos_http_port), Detached(),
                         ExportReader(Path.home()/".ssh/config"))


def serve(store, port):
    if any(name in os.environ for name in ("SSL_CERT_FILE", "SSL_CERT_DIR", "SSLKEYLOGFILE")):
        raise VaultError("启动前移除 TLS 环境覆盖")
    with store.locked() as fd:
        store.load(fd)
    address, index = tail_address()
    access = AccessLog(LOG_DIR)
    api = online_service(store)
    with LoggedServer(port, api, access) as local, TailServer(address, index, port, api, access) as tail:
        # Preserve v1 ordering across the two authenticated listeners.
        guard = threading.Lock()
        call = api.call
        def guarded(*args):
            if args[1].startswith("/v2/"):
                return call(*args)
            with guard:
                return call(*args)
        api.call = guarded
        thread = threading.Thread(target=tail.serve_forever, daemon=True)
        thread.start()
        try:
            api.balance_scheduler = True
            api.start()
            print("钥匙库 v13 已启动：仅本机回环与指定 Tailscale 网卡", flush=True)
            local.serve_forever()
        finally:
            api.stop.set()
            tail.shutdown()
            thread.join(timeout=5)


def make_agent():
    return {"Label": "com.example.keyvault",
            "ProgramArguments": ["/usr/bin/python3", "-B", str(ROOT/"production.py"), "serve"],
            "RunAtLoad": True, "KeepAlive": {"SuccessfulExit": False}, "ThrottleInterval": 30,
            "ProcessType": "Background", "Umask": 0o077,
            "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null"}


def diodos_http_port():
    # Inspect the active named process, not the menu state, environment proxies or arbitrary ports.
    ids = []
    for name in ("Diodos", "mihomo"):
        result = subprocess.run(("/usr/bin/pgrep", "-xi", name), capture_output=True, text=True, timeout=4)
        ids.extend(pid for pid in result.stdout.splitlines() if pid.isascii() and pid.isdigit())
    if not ids:
        raise VaultError("未确认 Diodos 本机 HTTP CONNECT 端口")
    ps = subprocess.run(("/bin/ps", "-ww", "-p", ",".join(ids), "-o", "pid=,ppid=,command="),
                        capture_output=True, check=True, text=True, timeout=4).stdout
    parents, children = set(), []
    for line in ps.splitlines():
        fields = line.strip().split(None, 2)
        if len(fields) != 3:
            continue
        pid, parent, command = fields
        if command.startswith("/Applications/Diodos.app/Contents/MacOS/Diodos"):
            parents.add(pid)
        if command.startswith("/Library/Application Support/Flycast/mihomo "):
            children.append((parent, command))
    allowed = Path.home()/"Library"/"Application Support"
    for parent, command in children:
        if parent not in parents:
            continue
        selected = re.search(r"(?:^| )-f (.+?)(?= +-\w|$)", command)
        if not selected:
            continue
        path = Path(selected[1]).resolve()
        if not path.is_relative_to(allowed) or path.name != "work-config.yaml" or path.stat().st_size > 4_000_000:
            continue
        values = {}
        with path.open(encoding="utf-8") as stream:
            for line in stream:
                match = re.fullmatch(r"(mixed-port|allow-lan):\s*(\w+)\s*(?:#.*)?", line)
                if match:
                    key, value = match.groups()
                    if key in values:
                        raise VaultError("Diodos 监听设置不唯一")
                    values[key] = value
        if values.get("allow-lan") == "false" and values.get("mixed-port", "").isdigit():
            return port_number(values["mixed-port"])
    raise VaultError("未确认 Diodos 本机 HTTP CONNECT 端口")


def check_all_today(store):
    proxy = diodos_http_port()
    rows = configure_outgoing(store, True)
    day = datetime.now(timezone.utc).date().isoformat()
    routes = {}
    for row in rows:
        routes.setdefault(row["key"], set()).add(row["egress"]["origin"])
    results, statuses = [], Counter()
    for row in rows:
        adapter = row["egress"]["adapter"]
        is_relay = adapter.endswith("-relay") or adapter == "new-api"
        if len(routes[row["key"]]) != 1:
            if is_relay:
                statuses["证据不足"] += 1
            results.append({"route": "relay" if is_relay else "official", "skip": "地址归属冲突"})
            continue
        if not reserve_check(store, row, day):
            results.append({"route": "relay" if is_relay else "official", "skip": "今日已计划"})
            continue
        activity = Counter()
        try:
            out = attempt(store, row, is_relay, wire=Transport(proxy_port=proxy, observe=lambda e: activity.update((e,)),
                                                              model_pages=1), deadline=12)
        except (OSError, RefreshBusy, RefreshExpired, VaultError, ValueError):
            out = {"status": "未取得"}
        if is_relay:
            statuses[out.get("probe", "证据不足")] += 1
        results.append(dict(out, route="relay" if is_relay else "official", wire=dict(activity)))
    return {"results": results, "relay_verdicts": dict(statuses), "vault": summary(store)}


def probe_usable(store, only=None, service=None):
    from concurrent.futures import ThreadPoolExecutor
    from vault import HttpError
    from v5_state import site, testable
    from usable import direct_site
    if service is None:
        service = online_service(store)
    service.owner_local = True
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        rows = [r for r in state["items"].values() if testable(r) and (not only or r["key"][-4:] in only)]
        for row in rows:
            row["watch_at"] = time.time()  # keep the balance timer off these rows while they are tested
        store.save(fd, vault_id, state)
    hosts = {}
    for row in rows:
        hosts.setdefault(site(row), []).append(row)
    # Which keys have had a model request leave: those are never run again by this command.
    paid, send = set(), service.send

    def counted(row, path, payload, guard):
        if payload is not None:
            paid.add(row["id"])
        return send(row, path, payload, guard)
    service.send = counted

    def run(group):
        for row in group:
            line = "%s …%s " % (site(row), row["key"][-4:])
            for attempt_number in range(3):
                try:
                    service.remote(vault_id, "items", row["id"], "check", {"what": ["usable"]},
                                   time.monotonic() + 58)
                    with store.locked() as fd:
                        record = store.load(fd)[1]["items"][row["id"]].get("usable") or {}
                    if direct_site(site(row)):
                        line += "官方：只验钥匙，" + ("可用" if record.get("ok", True) else str(record.get("title")))
                    else:
                        line += ("能用：" + "、".join(m["name"] for m in record["models"][:6]) if record.get("ok")
                                 else "用不了：" + str(record.get("title")))
                    break
                except HttpError as error:
                    if error.status in (409, 503) and attempt_number < 2 and row["id"] not in paid:
                        time.sleep(3)
                        continue
                    line += "没测成（HTTP %d%s）" % (error.status, "，请求已发出，不重发" if row["id"] in paid else "")
                    break
                except (VaultError, RefreshExpired, OSError, ValueError, TypeError):
                    line += "没测成"
                    break
            print(line, flush=True)

    with ThreadPoolExecutor(3) as pool:
        list(pool.map(run, hosts.values()))
    return 0


def test_stability(store, only=None, service=None):
    """The owner's explicit command. Each planned model is asked at most RUNS times; nothing is re-run."""
    from vault import HttpError
    from v5_state import site, testable
    from usable import RUNS, plan
    if service is None:
        service = online_service(store)
    service.owner_local = True
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        rows = [r for r in state["items"].values() if testable(r) and plan(r) and (not only or r["key"][-4:] in only)]
        for row in rows:
            row["watch_at"] = time.time()
        store.save(fd, vault_id, state)
    for row in rows:
        models = plan(row)
        print("%s …%s 计划 %d 个模型，最多 %d 次请求" % (site(row), row["key"][-4:], len(models), len(models) * RUNS),
              flush=True)
        for model in models:
            try:
                service.remote(vault_id, "items", row["id"], "check", {"what": ["stability"], "model": model},
                               time.monotonic() + 58)
            except (HttpError, VaultError, RefreshExpired, OSError, ValueError, TypeError) as error:
                print("  %s 没测成（%s）" % (model, type(error).__name__), flush=True)
                continue
            with store.locked() as fd:
                record = store.load(fd)[1]["items"][row["id"]].get("stability") or {}
            m = next((m for m in record.get("models", []) if m["name"] == model), None)
            if m:
                print("  %s：%s %d/%d%s" % (model, m["title"], m["ok"], m["sent"],
                                           "，中途断 %d 次" % m["breaks"] if m["breaks"] else ""), flush=True)
        with store.locked() as fd:
            stored = store.load(fd)[1]["items"][row["id"]]
        record = stored.get("stability") or {}
        if stored.get("size_limit"):
            print("  单次请求大小有限制（413）：长对话或多图请换线路或开新会话", flush=True)
        if record:
            print("  结论：%s %d/%d，受限模型 %d 个" % (record["title"], record["ok"], record["sent"], record["blocked"]),
                  flush=True)
    return 0


def import_text(store, source, keep, no_check, test=False):
    import text_import
    try:
        body = (text_import.decode(sys.stdin.buffer.read(text_import.MAX_TEXT + 1)[:text_import.MAX_TEXT])
                if source == "-" else text_import.read_source(source))
        vid, report = text_import.run(store, body)
    except VaultError as error:
        # Messages raised by the vault never contain input.
        print(str(error) + ("；源文件保留。" if source != "-" else ""), file=sys.stderr)
        return 1
    checks = []
    if not no_check:
        service = online_service(store)
        service.owner_local = True
        checks = text_import.verify(service, store, vid, report, test)
    print(text_import.text(report, checks, store.path/"vault.bin"))
    if source != "-":
        if keep or not report["lines"]:
            print("源文件保留：" + source)
        else:
            text_import.wipe(source)
            print("源文件已删除。")
    return 0


def tag_keys(store, tails, tag, remove=False):
    """The owner's own marks, set from the Mac. The phone only reads them."""
    if tag not in ("付费", "免费") and not re.fullmatch(r"同账号:[^\s,，:]{1,16}", tag):
        raise VaultError("标签只能是：付费、免费、同账号:名字")
    with store.locked() as fd:
        vault_id, state = store.load(fd)
        changed = 0
        for row in state["items"].values():
            if (row.get("key") or "")[-4:] not in tails:
                continue
            tags = [t for t in row.get("tags", []) if t != tag]
            if not remove:
                # One key is paid or free, and belongs to one account.
                clash = ("付费", "免费") if tag in ("付费", "免费") else ()
                tags = [t for t in tags if t not in clash and not (tag.startswith("同账号:") and t.startswith("同账号:"))]
                tags.append(tag)
            if tags != row.get("tags", []):
                row["tags"] = tags
                changed += 1
        if changed:
            store.save(fd, vault_id, state)
    return {"changed": changed}


def emit_counts(obj):
    print(json.dumps(obj, ensure_ascii=False, sort_keys=True))


def pair_to_file(store, name, path):
    """Only publish a new private file; never fall back to a terminal."""
    parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    created = None
    try:
        with store.locked() as fd:
            vault_id, state = store.load(fd)
            device, token = provision(state, name)

            def write_code():
                nonlocal created
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                output = os.open(path.name, flags, 0o600, dir_fd=parent)
                with os.fdopen(output, "w", encoding="utf-8") as stream:
                    created = os.fstat(output)
                    if not stat.S_ISREG(created.st_mode) or created.st_nlink != 1:
                        raise VaultError("配对码只写入新建的普通文件")
                    os.fchmod(output, 0o600)
                    stream.write("这是钥匙库的配对码。只复制下面这一行，到 App「设置」里粘贴并保存。\n\n"
                                 f"{token}\n\n用完请删掉这个文件，不要转发或截图。\n设备 ID：{device}\n")
                    stream.flush()
                    os.fsync(output)

            # Finish encryption first. Failed file creation must not authorize a device.
            try:
                store.save(fd, vault_id, state, before_replace=write_code)
            except BaseException:
                if created is not None:
                    try:
                        current = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
                        if os.path.samestat(created, current):
                            os.unlink(path.name, dir_fd=parent)
                    except FileNotFoundError:
                        pass
                raise
    finally:
        os.close(parent)


def main():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    parser = LocalArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for action in ("bootstrap", "summary", "launchagent-template", "devices", "items", "clear-refresh-approvals"):
        sub.add_parser(action)
    daily = sub.add_parser("check-all-today")
    daily.add_argument("--confirm-owner-daily-checks", action="store_true", required=True)
    sub.add_parser("probe-usable", help="实测每把钥匙现在能不能对话（每个模型一次很小的请求）").add_argument(
        "--only", help="只测末 4 位在此列表里的钥匙，逗号分隔")
    sub.add_parser("test-stability", help="对中转站的几个代表模型各连续发 5 次小请求，看稳不稳（计费）").add_argument(
        "--only", help="只测末 4 位在此列表里的钥匙，逗号分隔")
    pasted = sub.add_parser("import-text", help="从一段文字里认出名称、地址、钥匙并入库")
    pasted.add_argument("file", help="文本文件；- 表示从标准输入读")
    pasted.add_argument("--keep", action="store_true", help="导入后保留源文件（默认安全删除）")
    pasted.add_argument("--no-check", action="store_true", help="只入库，什么都不查")
    pasted.add_argument("--test", action="store_true", help="另外给中转站真发对话实测（花钱，每把最多 6 次）")
    mark = sub.add_parser("tag", help="给钥匙手工打标签：付费、免费、同账号:名字")
    mark.add_argument("--tails", required=True, help="钥匙末 4 位，逗号分隔")
    mark.add_argument("tag", help="付费 / 免费 / 同账号:名字")
    mark.add_argument("--remove", action="store_true")
    exported = sub.add_parser("import-export")
    exported.add_argument("file", type=Path)
    check = sub.add_parser("check-owner")
    check.add_argument("--confirm-owner-account-checks", action="store_true", required=True)
    check.add_argument("--include-configured-relays", action="store_true")
    check.add_argument("--one-tiny-probe-per-key", action="store_true")
    check.add_argument("--item")
    pair = sub.add_parser("add-device")
    pair.add_argument("label")
    pair.add_argument("--write-to", type=Path, metavar="PATH",
                      help="只把配对码写入新文件（0600），不覆盖已有文件，不在终端显示")
    sub.add_parser("revoke-device").add_argument("id")
    run = sub.add_parser("serve")
    run.add_argument("--port", type=port_number, default=PORT)
    dev = sub.add_parser("serve-dev")
    dev.add_argument("--dir", type=Path, required=True)
    dev.add_argument("--port", type=port_number, required=True)
    args = parser.parse_args()
    if args.command == "launchagent-template":
        sys.stdout.buffer.write(plistlib.dumps(make_agent(), sort_keys=True))
        return 0
    try:
        if args.command == "serve-dev":
            from v5_dev import serve_dev
            return serve_dev(args.dir, args.port, LoggedServer, AccessLog)
        secure_dir(APP)
        helper = APP/"vault-crypto"
        store = Store(APP/"vault", KeychainCodec(helper))
        if args.command == "bootstrap":
            if not helper.exists():
                with tempfile.TemporaryDirectory(prefix=".build-", dir=APP) as p:
                    binary = Path(p)/"vault-crypto"
                    subprocess.run(("/usr/bin/swiftc", "-O", "-module-cache-path", str(Path(p)/"modules"),
                                    str(ROOT/"vault_crypto.swift"), "-o", str(binary)),
                                   check=True, timeout=90)
                    subprocess.run((str(binary), "self-test"), check=True, timeout=5)
                    os.link(binary, helper)
            if not (store.path/"vault.bin").exists():
                store.init()
            with store.locked() as fd:
                store.load(fd)  # independent fresh helper process; failed Keychain access blocks import.
            print("钥匙串加密库已读回")
        elif args.command == "summary":
            emit_counts(summary(store))
        elif args.command == "check-all-today":
            emit_counts(check_all_today(store))
        elif args.command == "test-stability":
            return test_stability(store, set(args.only.split(",")) if args.only else None)
        elif args.command == "probe-usable":
            return probe_usable(store, set(args.only.split(",")) if args.only else None)
        elif args.command == "import-text":
            return import_text(store, args.file, args.keep, args.no_check, args.test)
        elif args.command == "tag":
            emit_counts(tag_keys(store, set(args.tails.split(",")), args.tag, args.remove))
        elif args.command == "import-export":
            with open_tty() as tty:
                count = staged_import(store, import_file(args.file, "export"), tty)
            emit_counts({"imported": count, "vault": summary(store)})
        elif args.command == "clear-refresh-approvals":
            with store.locked() as fd:
                vault_id, state = store.load(fd)
                count = 0
                for row in state["items"].values():
                    if row.get("egress"):
                        row["egress"] = None
                        count += 1
                if count:
                    store.save(fd, vault_id, state)
            emit_counts({"cleared": count})
        elif args.command == "check-owner":
            if (args.item and not ID.fullmatch(args.item) or
                    (args.include_configured_relays or args.one_tiny_probe_per_key) and not args.item):
                raise VaultError("中转与探针须单独选择一个明确条目")
            results = []
            for row in configure_outgoing(store, args.include_configured_relays, args.item):
                port = diodos_http_port()
                if not reserve_check(store, row, datetime.now(timezone.utc).date().isoformat()):
                    results.append({"skip": "今日已计划"})
                    continue
                try:
                    results.append(attempt(store, row, args.one_tiny_probe_per_key,
                                           wire=Transport(proxy_port=port, model_pages=1)))
                except (OSError, RefreshBusy, RefreshExpired, VaultError, ValueError):
                    results.append({"status": "未取得"})
            emit_counts({"results": results, "vault": summary(store)})
        elif args.command == "add-device" and args.write_to is not None:
            pair_to_file(store, args.label, args.write_to)
        elif args.command == "serve":
            serve(store, args.port)
        else:
            admin(args, store)
    except (OSError, ValueError, subprocess.SubprocessError, VaultError):
        print("操作未完成；未输出私有内容。请检查来源、证书、钥匙串及目录权限。", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0

if __name__ == "__main__":
    sys.exit(main())
