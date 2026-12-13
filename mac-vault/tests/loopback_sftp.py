#!/usr/bin/env python3
"""Isolated real OpenSSH/SFTP contract test. No production route or identity."""
import base64
import getpass
import hashlib
import hmac
from pathlib import Path
import socket
import stat
import subprocess
import tempfile
import time

def execute(*args):
    print("$", *(str(arg) for arg in args), flush=True)
    completed = subprocess.run(args, capture_output=True, text=True, check=False)
    print("[stdout]", completed.stdout, "[stderr]", completed.stderr, "[exit]",
          completed.returncode, sep="\n", flush=True)
    completed.check_returncode()


def fingerprint(key):
    return base64.b64encode(hashlib.sha256(key.asbytes()).digest()).decode("ascii").rstrip("=")


def read_once(port, username, key_file, expected, remote):
    import paramiko
    host = "127.0.0.1"
    if not remote.is_absolute() or remote.name != "business-export.v1.json":
        raise ValueError("not the single enrolled fixture")
    class Verify(paramiko.MissingHostKeyPolicy):
        def missing_host_key(self, client, hostname, key):
            if not hmac.compare_digest(fingerprint(key), expected):
                raise paramiko.SSHException("host identity does not match")
    with paramiko.SSHClient() as client:
        client.set_missing_host_key_policy(Verify())
        client.connect(host, port, username=username, key_filename=str(key_file),
                       look_for_keys=False, allow_agent=False, timeout=3, banner_timeout=3, auth_timeout=3,
                       channel_timeout=3)
        with client.open_sftp() as sftp:
            sftp.get_channel().settimeout(3)
            # Explicitly nominated temporary fixture only. No listing or upload.
            file = remote.as_posix()
            before = sftp.lstat(file)
            if not stat.S_ISREG(before.st_mode) or not 0 < before.st_size <= 4096:
                raise ValueError("not a bounded ordinary file")
            with sftp.open(file, "rb") as stream:
                opened = stream.stat()
                body = stream.read(4097)
                checked = stream.stat()
            again = sftp.lstat(file)
            def attrs(value):
                return value.st_mode, value.st_size, value.st_uid, value.st_gid, value.st_mtime
            if len(body) != before.st_size or not attrs(before) == attrs(opened) == attrs(checked) == attrs(again):
                raise ValueError("fixture changed during read")
            return body


def main():
    import paramiko
    with tempfile.TemporaryDirectory(prefix="example-sshd-fixture-") as t:
        workspace = Path(t).resolve()
        user = getpass.getuser()
        host_key, client_key = workspace/"server-ed25519", workspace/"fixture-ed25519"
        for file in (host_key, client_key):
            execute("/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(file))
        literal = workspace/"business-export.v1.json"
        dummy = b'{"schema":"fixture-only","label":"offline-01"}'
        literal.write_bytes(dummy)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        config = workspace/"fixture.conf"
        config.write_text(
            f"Port {port}\nListenAddress 127.0.0.1\nHostKey {host_key}\n"
            f"PidFile {workspace/'sshd.pid'}\nAuthorizedKeysFile {client_key}.pub\n"
            f"AllowUsers {user}\n"
            "StrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n"
            "PubkeyAuthentication yes\nPermitRootLogin no\nAllowTcpForwarding no\n"
            "PermitTTY no\nX11Forwarding no\nAllowAgentForwarding no\n"
            "Subsystem sftp internal-sftp\nForceCommand internal-sftp -R\n", encoding="utf-8")
        execute("/usr/sbin/sshd", "-t", "-f", str(config))
        public_fields = (workspace/"server-ed25519.pub").read_text().split()
        pin = fingerprint(paramiko.Ed25519Key(data=base64.b64decode(public_fields[1])))
        with (workspace/"server.stderr").open("wb") as diagnostic:
            args = ["/usr/sbin/sshd", "-D", "-e", "-f", str(config)]
            print("$", *args, flush=True)
            proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=diagnostic, start_new_session=True)
            try:
                for _ in range(25):
                    if proc.poll() is not None:
                        raise RuntimeError("sshd could not start")
                    try:
                        with socket.create_connection(("127.0.0.1", port), 0.1):
                            break
                    except OSError:
                        time.sleep(0.05)
                else:
                    raise RuntimeError("sshd never listened")
                assert read_once(port, user, client_key, pin, literal) == dummy
                print("PASS actual SSH/SFTP read, correct pin and nominated fixture", flush=True)
                try:
                    read_once(port, user, client_key, "0"*43, literal)
                except paramiko.SSHException:
                    print("PASS wrong host pin rejected", flush=True)
                else:
                    raise AssertionError("wrong pin")
                alternate = workspace/"alternate"
                alternate.mkdir()
                link = alternate/literal.name
                link.symlink_to(literal)
                try:
                    read_once(port, user, client_key, pin, link)
                except ValueError:
                    print("PASS nominated symlink refused before content read", flush=True)
                else:
                    raise AssertionError("symlink")
            finally:
                if proc.poll() is None:
                    proc.terminate()
                result = proc.wait(timeout=5)
                print("sshd exit:", result, flush=True)
        print("[sshd stderr]\n" + (workspace/"server.stderr").read_text(errors="replace"), flush=True)
        print("PASS test process closed; temporary state and keys will be removed")

if __name__ == "__main__":
    main()
