"""Run from batvia-cloud with python -m unittest test_mobile_contract."""
import secrets
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from fastapi.testclient import TestClient
import app


class MobileContract(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        token = secrets.token_hex(32)
        state = patch.multiple(app, ROOT=Path(folder.name), TOKEN=token, READY=True,
                               JOBS={}, CALLS={}, MAX_BYTES=256)
        state.start()
        self.addCleanup(state.stop)
        self.client = TestClient(app.app)
        self.addCleanup(self.client.close)
        self.client.headers["Authorization"] = "Bearer " + token
        self.url = "/v1/dubs?source=tr&target=en&consent=true"

    def tearDown(self):
        self.assertFalse(app.JOBS)
        self.assertEqual(list(app.ROOT.iterdir()), [])

    def test_auth(self):
        self.client.headers.clear()
        self.assertEqual(self.client.get("/v1/status").status_code, 401)

    def test_status(self):
        self.assertEqual(self.client.get("/v1/status").json()["max_video_seconds"], 300)

    def test_consent(self):
        self.assertEqual(self.client.post(self.url.replace("true","false")).status_code, 400)

    def test_same_language(self):
        self.assertEqual(self.client.post(self.url.replace("=en","=tr")).status_code, 400)

    def test_empty(self):
        self.assertEqual(self.client.post(self.url, content=b"").status_code, 400)

    def test_oversize(self):
        self.assertEqual(self.client.post(self.url, content=b"x"*257).status_code, 413)

    def test_stream_overflow(self):
        chunks = iter([b"x"*128, b"x"*129])
        self.assertEqual(self.client.post(self.url, content=chunks).status_code, 413)

    def test_unavailable(self):
        app.READY = False
        self.assertEqual(self.client.post(self.url).status_code, 503)
