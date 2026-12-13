"""Exercise the production CLI with a temporary vault and no real Keychain."""
from contextlib import redirect_stderr, redirect_stdout
import io
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch

import production
from test_vault import FakeCodec
from vault import require_device
from vault_data import Store


class PairFile(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.path = self.root / "配对 码.txt"
        self.codec = FakeCodec()
        self.store = Store(self.root / "vault", self.codec)
        self.store.init()

    def devices(self):
        with self.store.locked() as fd:
            return self.store.load(fd)[1]["devices"]

    def invoke(self, target, expected):
        out, err = io.StringIO(), io.StringIO()
        argv = ["production.py", "add-device", "假手机", "--write-to", str(target)]
        mask = os.umask(0)
        try:
            with patch("production.APP", self.root), patch("sys.argv", argv), \
                    patch("production.KeychainCodec", return_value=self.codec), \
                    patch("vault.open_tty", side_effect=AssertionError), \
                    patch("production.resource.setrlimit"), redirect_stdout(out), redirect_stderr(err):
                self.assertEqual(production.main(), expected)
        finally:
            os.umask(mask)
        self.assertFalse(out.getvalue())
        self.assertFalse("dv1_" in err.getvalue())
        self.assertEqual(bool(err.getvalue()), bool(expected))

    def test_silent_private_file_and_valid_device(self):
        self.invoke(self.path, 0)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        text = self.path.read_text(encoding="utf-8")
        for words in ("钥匙库的配对码", "复制", "App「设置」", "保存", "删掉这个文件"):
            self.assertTrue(words in text)
        token, = [line for line in text.splitlines() if line.startswith("dv1_")]
        devices = self.devices()
        device, = devices
        self.assertEqual(require_device({"devices": devices}, "Bearer " + token), device)
        self.assertNotIn(token, str(devices))
        self.invoke(self.path, 1)
        self.assertTrue(text == self.path.read_text(encoding="utf-8"))
        self.assertEqual(self.devices(), devices)

    def test_refuse_link_or_absent_parent(self):
        dest = self.root / "absent"
        self.path.symlink_to(dest)
        self.invoke(self.path, 1)
        self.invoke(dest / "pair.txt", 1)
        self.assertTrue(self.path.is_symlink())
        self.assertFalse(dest.exists())
        self.assertFalse(self.devices())

    def test_write_failure_does_not_register(self):
        with patch("os.fchmod", side_effect=OSError):
            self.invoke(self.path, 1)
        self.assertFalse(self.path.exists())
        self.assertFalse(self.devices())

    def test_failed_vault_replace_removes_output(self):
        with patch("os.replace", side_effect=OSError):
            self.invoke(self.path, 1)
        self.assertFalse(self.path.exists())
        self.assertFalse(self.devices())
