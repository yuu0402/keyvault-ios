"""Single owner-selected text export via the OpenSSH SFTP subsystem; no batch language."""
import hashlib
import ipaddress
import os
from pathlib import Path
import re
import shlex
import socket
import stat
import struct
import subprocess
import threading

from vault_data import read_limited, VaultError
from vault_upstream import checked_addresses
from v5_state import now

LIMIT = 65536
BLOCKED = re.compile(r"backdoor|master|disabled-example|192\.0\.2\.45", re.I)
ALIAS = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,100}")


def valid_path(path):
    return (isinstance(path, str) and 1 < len(path.encode()) <= 1024 and path.startswith("/")
            and all(c.isprintable() for c in path)
            and all(part not in ("", ".", "..", ".ssh", ".gnupg", ".aws", ".config", "proc", "dev", "sys", "etc")
                    for part in path.split("/")[1:]) and not BLOCKED.search(path))


def approved(config):
    # Read literal Host stanzas only. Never execute Include / Match exec / ProxyCommand;
    # OpenSSH runs with -F /dev/null and just the validated fields below.
    try:
        raw = read_limited(os.open(config, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 262144)
        groups = []
        group = None
        for line in raw.decode().splitlines():
            tokens = shlex.split(line.replace("=", " ", 1), comments=True)
            if not tokens:
                continue
            k, values = tokens[0].lower(), tokens[1:]
            if k == "host":
                group = {}
                groups.append((values, group))
            elif k == "match":
                group = None
            elif group is not None and k in ("hostname", "user", "identityfile", "port", "proxyjump", "proxycommand"):
                if k in group or len(values) != 1:
                    group["invalid"] = True
                else:
                    group[k] = values[0]
    except (OSError, ValueError, VaultError):
        return {}
    out, seen = {}, set()
    for names, options in groups:
        for alias in names:
            if alias.lower() in seen:
                out.pop(alias.lower(), None)
                continue
            seen.add(alias.lower())
            host = options.get("hostname", alias)
            user = options.get("user", "")
            port = options.get("port", "22")
            identity = options.get("identityfile", "")
            if (set(options) - {"hostname", "user", "identityfile", "port"}
                    or not ALIAS.fullmatch(alias) or not ALIAS.fullmatch(host)
                    or any(BLOCKED.search(x) for x in (alias, host, identity))
                    or not re.fullmatch("[0-9]{1,5}", port) or not 0 < int(port) <= 65535
                    or (user and not ALIAS.fullmatch(user))):
                continue
            key = None
            if identity:
                key = Path(identity.replace("~/.ssh/", str(config.parent) + "/", 1))
                if key.parent != config.parent or not ALIAS.fullmatch(key.name):
                    continue
            out[alias.lower()] = (alias, (host, port, user, key))
    return dict(out.values())


def u32(n):
    return struct.pack(">I", n)


def string(value):
    return u32(len(value)) + value


def protocol(stream, path):
    def read(n):
        data = stream.stdout.read(n)
        if len(data) != n:
            raise ValueError
        return data

    def send(code, body):
        stream.stdin.write(u32(1 + len(body)) + bytes([code]) + body)
        stream.stdin.flush()
        length, = struct.unpack(">I", read(4))
        if not 5 <= length <= LIMIT + 4096:
            raise ValueError
        return read(length)

    if send(1, u32(3))[:5] != b"\x02" + u32(3):
        raise ValueError
    seq = 0

    def request(code, body, expected):
        nonlocal seq
        seq += 1
        msg = send(code, u32(seq) + body)
        if msg[:5] != bytes([expected]) + u32(seq):
            raise ValueError
        return msg[5:]

    def attributes(raw):
        flags, size = struct.unpack_from(">IQ", raw)
        if flags & 5 != 5 or size > LIMIT:
            raise ValueError
        offset = 20 if flags & 2 else 12
        mode, = struct.unpack_from(">I", raw, offset)
        if not stat.S_ISREG(mode):
            raise ValueError
        # Reads may move atime. Compare size, owner, mode and mtime only.
        mtime = struct.unpack_from(">I", raw, offset + 8)[0] if flags & 8 else None
        return size, raw[:offset + 4], mtime

    name = string(path.encode())
    initial = attributes(request(7, name, 105))  # LSTAT: reject symlinks and non-regular files.
    size = initial[0]
    handle = request(3, name + u32(1) + u32(0), 102)  # OPEN, SSH_FXF_READ only
    if not 4 < len(handle) <= 260 or handle[:4] != u32(len(handle) - 4):
        raise ValueError
    try:
        result = bytearray()
        if attributes(request(8, handle, 105)) != initial:
            raise ValueError
        while len(result) < size:
            amount = min(16384, size - len(result))
            data = request(5, handle + struct.pack(">QI", len(result), amount), 103)
            if not 4 < len(data) <= amount + 4 or data[:4] != u32(len(data) - 4):
                raise ValueError
            result.extend(data[4:])
        if attributes(request(8, handle, 105)) != initial or attributes(request(7, name, 105)) != initial:
            raise ValueError
        return bytes(result)
    finally:
        request(4, handle, 101)


class Reader:
    def __init__(self, config):
        self.config = config

    def hosts(self):
        return sorted(approved(self.config))

    def read(self, alias, path, guard):
        host, port, user, key = approved(self.config)[alias]
        if not valid_path(path):
            raise ValueError
        try:
            ip = ipaddress.ip_address(host)
        except ValueError:
            addrs = checked_addresses(host, socket.getaddrinfo)
        else:
            addrs = checked_addresses(host, lambda *_: [(socket.AF_INET, socket.SOCK_STREAM,
                                      socket.IPPROTO_TCP, "", (str(ip), 443))])
        args = ["/usr/bin/ssh", "-F", "/dev/null", "-T", "-s", "-oBatchMode=yes",
                "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no", "-oClearAllForwardings=yes",
                "-oForwardAgent=no", "-oConnectTimeout=6", "-oIdentityAgent=none",
                "-oIdentitiesOnly=yes", "-oHostKeyAlias=" + host, "-p", port]
        if user:
            args.extend(["-l", user])
        if key:
            info = key.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or key.parent.is_symlink():
                raise ValueError
            args.extend(["-i", str(key)])
        args.extend([addrs[0][1][0], "sftp"])
        with guard.sending(alias, path):
            proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, env={"PATH": "/usr/bin:/bin"})
        timer = threading.Timer(max(0, min(18, guard.deadline - guard.clock())), proc.kill)
        timer.daemon = True
        timer.start()
        try:
            with proc:
                try:
                    data = protocol(proc, path)
                    guard.check()
                    return data
                finally:
                    proc.kill()
        finally:
            timer.cancel()


class ExportReader(Reader):
    """Explicit, owner-prepared sealed exports only. Never enumerate machines in overview."""
    def hosts(self):
        return []

    def accepts(self, alias, path):
        return (isinstance(alias, str) and ALIAS.fullmatch(alias) is not None
                and not BLOCKED.search(alias) and valid_path(path)
                and path.endswith("/example-vault.age") and alias in approved(self.config))

    def read(self, alias, path, guard):
        if not self.accepts(alias, path):
            raise ValueError
        raw = super().read(alias, path, guard)
        # Keep the envelope sealed. No passphrase or remote private key is ever requested.
        import base64
        lines = raw.strip().splitlines()
        if (len(lines) < 3 or lines[0] != b"-----BEGIN AGE ENCRYPTED FILE-----"
                or lines[-1] != b"-----END AGE ENCRYPTED FILE-----"
                or not base64.b64decode(b"".join(lines[1:-1]), validate=True).startswith(b"age-encryption.org/v1\n")):
            raise ValueError
        return raw


def sync(src, reader, guard):
    try:
        data = reader.read(src["host"], src["path"], guard)
        if not isinstance(data, bytes) or len(data) > LIMIT or b"\x00" in data:
            raise ValueError
        text = data.decode()
        digest = hashlib.sha256(data).hexdigest()
        if src.get("digest") and digest != src["digest"]:
            src["changed_at"] = now()
        src.update(content=text, digest=digest, fingerprint=digest[:12], size=len(data),
                   state="ok", detail="同步成功")
    except (KeyError, OSError, ValueError, VaultError, struct.error, subprocess.SubprocessError):
        src.update(state="error", detail="没能读取这个文件，请检查主机、文件和权限。")
    src["synced_at"] = now()


def view(src):
    return {k: src[k] for k in ("id", "label", "host", "path", "item_id", "state", "detail",
                                "synced_at", "changed_at", "size", "fingerprint")}
