"""V8 linking: synthetic store, manually supplied values, no client configuration or network."""
import secrets
from contextlib import redirect_stdout
from io import StringIO
import unittest

import test_v7
from provider_directory import snapshot
from vault import HttpError


class RouteLink(unittest.TestCase):
    def setUp(self):
        fixture = test_v7.Directory()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.api, self.auth, self.state = fixture.api, fixture.auth, fixture.state
        self.addCleanup(self.api.send.assert_not_called)
        with redirect_stdout(StringIO()):
            self.route, self.login = snapshot(fixture.store, fixture.records, True)
        self.body = dict(label="My line", provider="openai", base_url=self.route["base_url"],
                         api_key=secrets.token_hex(16), directory_id=self.route["id"])

    def call(self, path="/v2/overview", body=None):
        return self.api.call("GET" if body is None else "POST", path, self.auth, body or {})

    def reject(self, code, **changes):
        before = self.state()
        with self.assertRaises(HttpError) as failure:
            self.call("/v2/items", dict(self.body, **changes))
        self.assertEqual(failure.exception.status, code)
        self.assertEqual(before, self.state())

    def test_link_mask_and_restore(self):
        old = self.call()
        self.assertTrue(old["server"]["directory_linking"])
        self.assertGreaterEqual(old["server"]["build"], 8)
        result = self.call("/v2/items", self.body)["item"]
        self.assertNotIn(self.body["api_key"], repr(result))
        self.assertTrue(result["masked_key"])
        items = self.call()["items"]
        self.assertEqual(len(items), len(old["items"]))
        self.assertNotIn(self.route, items)
        self.assertIn(self.login, items)
        self.reject(409, api_key=secrets.token_hex(16))
        self.call("/v2/items/"+result["id"]+"/delete", dict(confirm=result["id"]))
        self.assertIn(self.route, self.call()["items"])

    def test_reject_invalid_targets(self):
        self.reject(409, directory_id=self.login["id"])
        self.reject(404, directory_id="0"*32)
        self.reject(409, base_url="https://elsewhere.example/v1")
        self.reject(409, base_url="")
        self.reject(400, directory_id=[])

    def test_duplicate_across_provider_labels(self):
        body = dict(self.body)
        del body["directory_id"]
        self.call("/v2/items", body)
        self.reject(409, provider="new-api")
        self.assertIn(self.route, self.call()["items"])
        self.call("/v2/items",dict(self.body, api_key=secrets.token_hex(16)))
        self.assertNotIn(self.route, self.call()["items"])

    def test_different_origin_detaches(self):
        item = self.call("/v2/items", self.body)["item"]
        self.call("/v2/items/"+item["id"]+"/update",
                  dict(base_url="https://other.example/v1", api_key=secrets.token_hex(16)))
        self.assertIn(self.route, self.call()["items"])
