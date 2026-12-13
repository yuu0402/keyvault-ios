"""The phone's encrypted backup: the service stores and returns one opaque blob, for paired devices only."""
import tempfile
import unittest
from pathlib import Path

from v5_dev import build
from vault import HttpError


class Backup(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.api, token, _ = build(Path(folder.name))
        self.auth = "Bearer " + token

    def call(self, body, auth=None):
        return self.api.call("POST", "/v2/backup", auth or self.auth, body)

    def test_store_and_read_back(self):
        self.assertEqual(self.call({})["blob"], "")
        self.assertEqual(self.call({"blob": "Y2lwaGVy+/=", "count": 3})["blob"], "Y2lwaGVy+/=")
        held = self.call({})
        self.assertEqual((held["blob"], held["count"], held["has_previous"]), ("Y2lwaGVy+/=", 3, False))
        self.assertTrue(held["at"])

    def test_the_replaced_copy_is_kept(self):
        self.call({"blob": "Zmlyc3Q=", "count": 40})
        now = self.call({"blob": "c2Vjb25k", "count": 2})
        self.assertEqual((now["count"], now["previous_count"], now["has_previous"]), (2, 40, True))
        self.assertEqual(self.call({"previous": True})["blob"], "Zmlyc3Q=")

    def test_nothing_replaces_a_copy_with_nothing(self):
        self.call({"blob": "Zmlyc3Q=", "count": 40})
        for body in ({"blob": "", "count": 1}, {"blob": "c2Vjb25k", "count": 0}, {"blob": "c2Vjb25k"}):
            with self.assertRaises(HttpError):
                self.call(body)
        self.assertEqual(self.call({})["blob"], "Zmlyc3Q=")

    def test_only_a_paired_device_and_only_bounded_base64(self):
        with self.assertRaises(HttpError) as refused:
            self.call({}, auth="Bearer " + "x" * 43)
        self.assertEqual(refused.exception.status, 401)
        for body in ({"blob": "a" * 48_001}, {"blob": "not base64 !"}, {"blob": 1}, {"other": "x"}):
            with self.assertRaises(HttpError, msg=str(body)[:40]):
                self.call(body)


if __name__ == "__main__":
    unittest.main()
