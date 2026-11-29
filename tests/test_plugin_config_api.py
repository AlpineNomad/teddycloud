#!/usr/bin/env python3
"""Integration tests for the TeddyCloud plugin config API.

Run against a local server with:

    TEDDYCLOUD_BASE_URL=http://127.0.0.1:8080 \
        python3 tests/test_plugin_config_api.py
"""

import http.client
import json
import os
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


BASE_URL = os.environ.get("TEDDYCLOUD_BASE_URL", "http://127.0.0.1:80").rstrip("/")
MAX_CONFIG_SIZE = 16 * 1024


class PluginConfigApiTests(unittest.TestCase):
    @classmethod
    def request(cls, method, path, body=None, timeout=10):
        headers = {}
        if body is not None:
            headers["Content-Type"] = "application/json"
            headers["Connection"] = "close"

        request = urllib.request.Request(
            f"{BASE_URL}{path}", data=body, method=method, headers=headers
        )
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.getcode(), response.headers, response.read()
        except urllib.error.HTTPError as exc:
            try:
                return exc.code, exc.headers, exc.read()
            finally:
                exc.close()

    @classmethod
    def streamed_request(cls, chunks):
        target = urllib.parse.urlsplit(BASE_URL)
        connection = http.client.HTTPConnection(
            target.hostname, target.port or 80, timeout=10
        )
        try:
            payload = b"".join(chunks)
            connection.putrequest("POST", cls.endpoint)
            connection.putheader("Content-Type", "application/json")
            connection.putheader("Content-Length", str(len(payload)))
            connection.putheader("Connection", "close")
            connection.endheaders()
            for chunk in chunks:
                connection.send(chunk)
                time.sleep(0.005)

            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    @classmethod
    def declared_size_request(cls, content_length):
        target = urllib.parse.urlsplit(BASE_URL)
        connection = http.client.HTTPConnection(
            target.hostname, target.port or 80, timeout=10
        )
        try:
            connection.putrequest("POST", cls.endpoint)
            connection.putheader("Content-Type", "application/json")
            connection.putheader("Content-Length", str(content_length))
            connection.putheader("Expect", "100-continue")
            connection.putheader("Connection", "close")
            connection.endheaders()

            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    @classmethod
    def chunked_request(cls, chunks):
        target = urllib.parse.urlsplit(BASE_URL)
        connection = http.client.HTTPConnection(
            target.hostname, target.port or 80, timeout=10
        )
        try:
            connection.request(
                "POST",
                cls.endpoint,
                body=chunks,
                headers={"Content-Type": "application/json", "Connection": "close"},
                encode_chunked=True,
            )
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    @classmethod
    def wait_for_server(cls, timeout_seconds=12.0):
        deadline = time.time() + timeout_seconds
        last_error = None
        while time.time() < deadline:
            try:
                status, _, _ = cls.request("GET", "/web/")
                if status == 200:
                    return
            except Exception as exc:  # pragma: no cover - startup diagnostics
                last_error = exc
            time.sleep(0.5)
        raise RuntimeError(f"TeddyCloud API not reachable at {BASE_URL}: {last_error!r}")

    @classmethod
    def setUpClass(cls):
        cls.wait_for_server()
        status, _, body = cls.request("GET", "/api/settings/get/internal.configdirfull")
        if status != 200:
            raise RuntimeError(f"Could not resolve TeddyCloud config directory: {status}")

        cls.config_dir = Path(body.decode("utf-8").strip())
        cls.case_number = 0

    def setUp(self):
        type(self).case_number += 1
        type(self).plugin_name = f"PluginConfigApiTest{os.getpid()}_{self.case_number}"
        type(self).endpoint = f"/api/plugins/config/{self.plugin_name}"
        type(self).config_path = self.config_dir / f"plugin.{self.plugin_name}.json"
        type(self).tmp_path = self.config_dir / f"plugin.{self.plugin_name}.json.tmp"
        self.config_path.unlink(missing_ok=True)
        self.tmp_path.unlink(missing_ok=True)

    def tearDown(self):
        self.config_path.unlink(missing_ok=True)
        self.tmp_path.unlink(missing_ok=True)

    def save(self, payload):
        return self.request("POST", self.endpoint, payload)

    def load(self):
        return self.request("GET", self.endpoint)

    def test_missing_config_returns_404(self):
        status, _, _ = self.load()
        self.assertEqual(status, 404)

    def test_round_trip_preserves_the_json_document(self):
        payload = b'{\n  "language": "de", "largeInteger": 9007199254740993\n}\n'

        status, _, body = self.save(payload)
        self.assertEqual((status, body), (200, b"OK"))
        self.assertEqual(self.config_path.read_bytes(), payload)

        status, headers, body = self.load()
        self.assertEqual(status, 200)
        self.assertEqual(headers.get_content_type(), "application/json")
        self.assertIn("no-cache", headers.get("Cache-Control", ""))
        self.assertEqual(body, payload)
        self.assertEqual(json.loads(body)["largeInteger"], 9007199254740993)

    def test_save_replaces_an_existing_config(self):
        self.assertEqual(self.save(b'{"version":1}')[0], 200)
        self.assertEqual(self.save(b'{"version":2,"enabled":true}')[0], 200)

        status, _, body = self.load()
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"version": 2, "enabled": True})

    def test_success_and_validation_error_allow_connection_reuse(self):
        target = urllib.parse.urlsplit(BASE_URL)
        connection = http.client.HTTPConnection(
            target.hostname, target.port or 80, timeout=10
        )
        try:
            connection.request(
                "POST",
                self.endpoint,
                body=b'{"persistent":true}',
                headers={"Content-Type": "application/json"},
            )
            response = connection.getresponse()
            self.assertEqual((response.status, response.read()), (200, b"OK"))
            self.assertFalse(response.will_close)

            connection.request(
                "POST",
                self.endpoint,
                body=b'{"broken":',
                headers={"Content-Type": "application/json"},
            )
            response = connection.getresponse()
            self.assertEqual(response.status, 400)
            response.read()
            self.assertFalse(response.will_close)

            connection.request("GET", self.endpoint)
            response = connection.getresponse()
            self.assertEqual((response.status, response.read()), (200, b'{"persistent":true}'))
        finally:
            connection.close()

    def test_segmented_request_body_is_read_completely(self):
        chunks = [b'{"sent":', b'"in several ', b'TCP writes"}']

        status, _, _ = self.streamed_request(chunks)
        self.assertEqual(status, 200)
        self.assertEqual(self.load()[2], b"".join(chunks))

    def test_json_at_size_limit_is_accepted(self):
        prefix = b'{"value":"'
        suffix = b'"}'
        payload = prefix + (b"x" * (MAX_CONFIG_SIZE - len(prefix) - len(suffix))) + suffix
        self.assertEqual(len(payload), MAX_CONFIG_SIZE)

        status, _, _ = self.save(payload)
        self.assertEqual(status, 200)
        self.assertEqual(self.config_path.read_bytes(), payload)
        self.assertEqual(self.load()[2], payload)

    def test_chunked_request_body_is_rejected(self):
        status, _, _ = self.chunked_request([b'{"transfer":', b'"chunked"}'])

        self.assertEqual(status, 400)
        self.assertFalse(self.config_path.exists())

    def test_invalid_json_does_not_replace_the_previous_config(self):
        original = b'{"valid":true}'
        self.assertEqual(self.save(original)[0], 200)

        for invalid in (b"", b'{"broken":', b'{"valid":false} trailing'):
            with self.subTest(invalid=invalid):
                status, _, _ = self.save(invalid)
                self.assertEqual(status, 400)
                self.assertEqual(self.load()[2], original)
                self.assertEqual(self.config_path.read_bytes(), original)

    def test_oversized_json_does_not_replace_the_previous_config(self):
        original = b'{"valid":true}'
        self.assertEqual(self.save(original)[0], 200)
        status, _, _ = self.declared_size_request(MAX_CONFIG_SIZE + 1)
        self.assertEqual(status, 400)
        self.assertEqual(self.load()[2], original)

    def test_invalid_plugin_names_are_rejected(self):
        invalid_names = [".hidden", "trailing.", "has space", "x" * 65, "bad/name"]
        for name in invalid_names:
            with self.subTest(name=name):
                encoded = urllib.parse.quote(name, safe="")
                status, _, _ = self.request(
                    "POST", f"/api/plugins/config/{encoded}", b"{}"
                )
                self.assertEqual(status, 400)

    def test_corrupt_file_is_not_returned_as_json(self):
        self.config_path.write_bytes(b'{"broken":')

        status, _, _ = self.load()
        self.assertEqual(status, 500)

    def test_oversized_file_is_not_returned(self):
        self.config_path.write_bytes(b" " * (MAX_CONFIG_SIZE + 1))

        status, _, _ = self.load()
        self.assertEqual(status, 500)


if __name__ == "__main__":
    unittest.main(verbosity=2)
