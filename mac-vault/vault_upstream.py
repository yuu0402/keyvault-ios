"""Small fixed upstream capabilities; never use the local HTTP query as an upstream path."""
from contextlib import contextmanager
import http.client
import ipaddress
import json
import socket
import ssl
import threading
import time
from urllib.parse import urlencode, urlsplit

from vault_data import MODEL, OFFICIAL, VaultError, base_url, origin, quota, strict_json

ANTHROPIC_ROUTES = ("anthropic", "anthropic-relay", "anthropic-bearer-relay")
PATHS = {
    ("openai", "models"): "/v1/models",
    ("anthropic", "models"): "/v1/models",
    ("anthropic-relay", "models"): "/v1/models",
    ("anthropic-bearer-relay", "models"): "/v1/models",
    ("openai-relay", "models"): "/v1/models",
    ("anthropic", "probe"): "/v1/messages",
    ("anthropic-relay", "probe"): "/v1/messages",
    ("anthropic-bearer-relay", "probe"): "/v1/messages",
    ("openai-relay", "probe"): "/v1/chat/completions",
    ("new-api", "probe"): "/v1/chat/completions",
    ("new-api", "models"): "/v1/models",
    ("new-api", "usage"): "/api/usage/token/",
}
IPV4_DENY = tuple(map(ipaddress.ip_network, (
    "0.0.0.0/8", (bytes([100, 64, 0, 0]), 10), "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24",
    "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/3", "192.0.2.45/32",
)))
IPV6_PUBLIC = ipaddress.ip_network("2000::/3")
IPV6_DENY = tuple(map(ipaddress.ip_network, (
    "2001::/23", "2001:db8::/32", "2002::/16", "3ffe::/16", "3fff::/20",
)))
BODY_MAX = 256 * 1024


def adapter_allowed(provider, root, adapter):
    if adapter in ("anthropic-relay", "anthropic-bearer-relay"):
        return provider == "anthropic" and root not in OFFICIAL.values()
    if adapter == "openai-relay":
        return provider == "openai" and root not in OFFICIAL.values()
    if adapter == "new-api":
        return provider in ("openai", "new-api") and root not in OFFICIAL.values()
    return adapter == provider and OFFICIAL.get(adapter) == root


def checked_addresses(host, resolver):
    # Query an absolute DNS name. Reject the whole answer set if any entry is unsafe.
    answers = resolver(host + ".", 443, socket.AF_UNSPEC, socket.SOCK_STREAM,
                       socket.IPPROTO_TCP)
    if not answers or len(answers) > 32:
        raise ValueError
    approved = []
    for family, socktype, protocol, _, address in answers:
        if socktype != socket.SOCK_STREAM or protocol != socket.IPPROTO_TCP:
            raise ValueError
        ip = ipaddress.ip_address(address[0])
        if (address[1] != 443 or not ip.is_global or ip.is_multicast or ip.is_reserved or
                ip.is_link_local or ip.is_loopback or ip.is_unspecified):
            raise ValueError
        if family == socket.AF_INET and ip.version == 4 and len(address) == 2:
            if any(ip in net for net in IPV4_DENY):
                raise ValueError
            numeric = (str(ip), 443)
        elif family == socket.AF_INET6 and ip.version == 6 and len(address) == 4:
            if (address[2:] != (0, 0) or "%" in address[0] or ip not in IPV6_PUBLIC or
                    any(ip in net for net in IPV6_DENY)):
                raise ValueError
            numeric = (str(ip), 443, 0, 0)
        else:
            raise ValueError
        approved.append((family, numeric))
    # Prefer IPv4 when both have already passed the same screening.
    return sorted(set(approved), key=lambda entry: entry[0] != socket.AF_INET)


def remaining(deadline):
    left = deadline - time.monotonic()
    if left <= 0:
        raise TimeoutError
    return min(left, 4)


class PinnedHTTPS(http.client.HTTPSConnection):
    def __init__(self, host, addresses, deadline):
        # PROTOCOL_TLS_CLIENT validates certificates/hostnames without honoring SSLKEYLOGFILE.
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_default_certs()
        super().__init__(host, port=443, timeout=remaining(deadline), context=context)
        self.auto_open = 0  # No implicit reconnection during credential-bearing sends.
        self.addresses, self.deadline = addresses, deadline

    def connect(self):
        for family, address in self.addresses:
            with socket.socket(family, socket.SOCK_STREAM, socket.IPPROTO_TCP) as raw:
                try:
                    raw.settimeout(remaining(self.deadline))
                    raw.connect(address)  # Numeric tuple from this request's vetted DNS results.
                    if ipaddress.ip_address(raw.getpeername()[0]) != ipaddress.ip_address(address[0]):
                        raise ValueError
                    raw.settimeout(remaining(self.deadline))
                    secure = self._context.wrap_socket(raw, server_hostname=self.host)
                    try:
                        secure.settimeout(remaining(self.deadline))
                    except BaseException:
                        secure.close()
                        raise
                    self.sock = secure
                    return
                except ssl.SSLCertVerificationError:
                    raise
                except OSError:
                    continue
        raise OSError


class DiodosHTTPS(http.client.HTTPSConnection):
    """The sole local proxy peer. Provider headers are sent only inside verified TLS."""
    def __init__(self, host, port, deadline):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_default_certs()
        super().__init__("127.0.0.1", port=port, timeout=remaining(deadline), context=context)
        self.set_tunnel(host, port=443, headers={"Host": host + ":443"})
        self.auto_open = 0


def proxy_dns_guard(host, resolver):
    # A trusted HTTP CONNECT listener resolves fake addresses itself. Never dial a fake IP.
    answers = resolver(host + ".", 443, socket.AF_UNSPEC, socket.SOCK_STREAM, socket.IPPROTO_TCP)
    network = ipaddress.ip_network("198.18.0.0/15")
    if answers and len(answers) <= 32 and all(
        family == socket.AF_INET and kind == socket.SOCK_STREAM and proto == socket.IPPROTO_TCP
        and len(addr) == 2 and addr[1] == 443 and ipaddress.ip_address(addr[0]) in network
        for family, kind, proto, _, addr in answers
    ):
        return
    checked_addresses(host, lambda *_: answers)


class Transport:
    def __init__(self, resolver=socket.getaddrinfo, connection=PinnedHTTPS, *, proxy_port=None, observe=None,
                 model_pages=4):
        self.resolver, self.connection = resolver, connection
        self.proxy_port = proxy_port
        self.observe = observe or (lambda event: None)
        self.model_pages = model_pages

    def __call__(self, root, adapter, operation, key, guard, cursor=None):
        if root != base_url(root, "") or root.endswith("/v1"):
            raise ValueError
        if adapter in ("new-api", "anthropic-relay", "anthropic-bearer-relay", "openai-relay"):
            if root in OFFICIAL.values():
                raise ValueError
        elif OFFICIAL.get(adapter) != root:
            raise ValueError
        path = PATHS[(adapter, operation)]
        headers = {"Accept": "application/json", "Connection": "close"}
        body = None
        if operation == "probe":
            model = cursor
            if not isinstance(model, str) or not MODEL.fullmatch(model) or key.casefold() in model.casefold():
                raise ValueError
            body = json.dumps({"model": model, "max_tokens": 8, "temperature": 0,
                               "messages": [{"role": "user", "content": "Return only the integer 7."}]},
                              separators=(",", ":")).encode("ascii")
            headers["Content-Type"] = "application/json"
        if adapter in ANTHROPIC_ROUTES:
            headers["anthropic-version"] = "2023-06-01"
            if adapter == "anthropic-bearer-relay":
                headers["Authorization"] = "Bearer " + key
            else:
                headers["x-api-key"] = key
            if operation != "probe":
                params = {"limit": 100}
                if cursor is not None:
                    if not MODEL.fullmatch(cursor) or key in cursor:
                        raise ValueError
                    params["after_id"] = cursor
                path += "?" + urlencode(params)
        else:
            headers["Authorization"] = "Bearer " + key
        host = urlsplit(root).hostname
        headers["Host"] = host
        if self.proxy_port is None:
            addresses = checked_addresses(host, self.resolver)
            conn = self.connection(host, addresses, guard.deadline)
        else:
            proxy_dns_guard(host, self.resolver)
            conn = DiodosHTTPS(host, self.proxy_port, guard.deadline)
        guard.authorize(root, *([cursor] if cursor is not None else []))
        try:
            # DNS and TLS setup can block; repeat the authorization at the actual send.
            conn.connect()
            with guard.sending(root, *([cursor] if cursor is not None else [])):
                if conn.sock is None:
                    raise OSError
                conn.sock.settimeout(remaining(guard.deadline))
                guard.check()
                if body is None:
                    conn.request("GET", path, headers=headers)
                else:
                    conn.request("POST", path, body=body, headers=headers)
                self.observe("sent:" + operation)
            guard.check()
            with conn.getresponse() as resp:
                self.observe("http:" + operation + ":" + str(resp.status))
                # Never follow a redirect or read/store an upstream error body.
                if resp.status != 200 or resp.getheader("Content-Encoding", "identity") != "identity":
                    return None
                limit = 16 * 1024 if operation == "probe" else BODY_MAX
                body = resp.read(limit + 1)
                guard.check()
                if len(body) > limit:
                    return None
                parsed = strict_json(body)
                return parsed if isinstance(parsed, dict) else None
        finally:
            conn.close()


def counter(value):
    return type(value) is int and 0 <= value < 10**18


def model_result(call, adapter, safe_value, pages=4):
    models, visited, cursor, partial = {}, set(), None, False
    for _ in range(pages if adapter in ANTHROPIC_ROUTES else 1):
        doc = call("models", cursor)
        if not isinstance(doc, dict) or not isinstance(doc.get("data"), list):
            return "unknown", []
        for row in doc["data"]:
            model = row.get("id") if isinstance(row, dict) else None
            if not isinstance(model, str) or not MODEL.fullmatch(model) or not safe_value(model):
                partial = True
            elif model.casefold() not in models:
                if len(models) >= 512:
                    partial = True
                else:
                    models[model.casefold()] = model
        if adapter not in ANTHROPIC_ROUTES or doc.get("has_more") is not True:
            break
        cursor = doc.get("last_id")
        if not isinstance(cursor, str) or not MODEL.fullmatch(cursor) or not safe_value(cursor) or cursor in visited:
            partial = True
            break
        visited.add(cursor)
    else:
        partial = True  # Reached the bounded pagination limit with more upstream rows.
    values = sorted(models.values(), key=str.casefold)
    return ("partial" if partial else "available" if values else "empty"), values


def fetch(item, transport, guard, safe_value):
    adapter = item["egress"]["adapter"]
    root, key = item["egress"]["origin"], item["key"]
    if not key or root != origin(item["base_url"]) or not adapter_allowed(item["provider"], root, adapter):
        raise ValueError

    def call(operation, cursor=None):
        guard.authorize(root, *([cursor] if cursor is not None else []))
        try:
            result = transport(root, adapter, operation, key, guard, cursor)
            guard.check()
            return result
        except (OSError, http.client.HTTPException, ValueError, VaultError, RecursionError):
            return None

    models = model_result(call, adapter, safe_value, getattr(transport, "model_pages", 4))
    if adapter != "new-api":
        return models, quota("unsupported", "此版本不查询该服务商的额度")
    usage = call("usage")
    data = usage.get("data") if isinstance(usage, dict) and usage.get("code") is True else None
    if isinstance(data, dict):
        if data.get("unlimited_quota") is True:
            return models, quota("available", "令牌额度无限（不代表账号余额）")
        if data.get("unlimited_quota") is False and counter(data.get("total_available")):
            return models, quota("available", "令牌剩余额度 " + str(data["total_available"]))
    return models, quota()


class RefreshExpired(Exception):
    pass


class RefreshBusy(Exception):
    pass


class RefreshGuard:
    """One deadline and cancellation flag for every page, credential send and commit."""
    def __init__(self, authorizer, timeout, clock=time.monotonic):
        self.authorizer, self.clock = authorizer, clock
        self.deadline = clock() + timeout
        self.cancelled = threading.Event()

    def check(self):
        if self.cancelled.is_set() or self.clock() >= self.deadline:
            raise RefreshExpired

    @contextmanager
    def sending(self, *metadata):
        self.check()
        # The authorizer holds the same file lock as revoke/disable/reapprove.
        with self.authorizer(metadata):
            self.check()
            yield

    def authorize(self, *metadata):
        with self.sending(*metadata):
            pass


class Upstream:
    def __init__(self, transport, timeout=8, clock=time.monotonic):
        self.transport = transport
        self.timeout, self.clock = timeout, clock
        self.slot = threading.Lock()

    def refresh(self, item, guard, safe_value):
        if not self.slot.acquire(blocking=False):
            raise RefreshBusy
        result, event = [], threading.Event()

        def run():
            try:
                result.append((True, fetch(item, self.transport, guard, safe_value)))
            except Exception as error:
                result.append((False, error))  # Caller maps errors; nothing printed.
            finally:
                self.slot.release()
                event.set()

        try:
            threading.Thread(target=run, daemon=True).start()
        except BaseException:
            self.slot.release()
            raise
        if not event.wait(max(0, guard.deadline - guard.clock())):
            guard.cancelled.set()
            raise RefreshExpired
        guard.check()
        success, value = result[0]
        if not success:
            raise value
        return value
