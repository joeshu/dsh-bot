"""Run the exact Python toolkit shipped via the Swift runtime against local fixtures."""
import http.server
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import tempfile
import textwrap
from threading import Thread
import types
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]

def load_toolkit():
    swift = (ROOT / "ios/Sources/Runtime/EmbeddedPythonRunner.swift").read_text()
    body = textwrap.dedent(swift.split('let source = """', 1)[1].split('"""', 1)[0])
    body = body.replace(r"\(toolkitVersionMarker)", "# toolkit", 1).replace(r"\\", "\\")
    toolkit = types.ModuleType("dsbot_toolkit")
    exec(compile(body, "EmbeddedPythonRunner.swift:toolkit", "exec"), toolkit.__dict__)
    return toolkit

class ToolkitTests(unittest.TestCase):
    def setUp(self):
        self.dt = load_toolkit()

    def test_no_network_for_bypass_or_insecure_headers(self):
        with patch.object(self.dt.urllib.request, "build_opener") as opener:
            self.assertEqual(self.dt.http_request("https://localhost", verify=False)["error_kind"],
                             "tls_verification_required")
            self.assertEqual(self.dt.http_request("http://localhost", headers={"Authorization": "fixture"})["error_kind"],
                             "invalid_request")
            self.assertEqual(self.dt.http_request("file:///fixture")["error_kind"], "invalid_request")
            opener.assert_not_called()

    def test_invalid_ca_does_not_raise_or_fall_back(self):
        with patch.dict(os.environ, {"SSL_CERT_FILE": "/missing/test-ca.pem"}):
            self.assertEqual(self.dt.http_request("https://localhost")["error_kind"], "tls_configuration")

    def test_transport_categories_and_no_address_inference(self):
        for reason, kind in [(socket.gaierror(-2, "not found"), "dns"), (TimeoutError("deadline"), "timeout"),
                             (ssl.SSLError("other handshake failure"), "tls_handshake"),
                             (ConnectionRefusedError("refused"), "transport")]:
            with self.subTest(kind=kind), patch.object(self.dt.urllib.request, "build_opener") as opener:
                opener.return_value.open.side_effect = urllib.error.URLError(reason)
                self.assertEqual(self.dt.http_request("https://localhost")["error_kind"], kind)

    def test_redirect_refuses_downgrade_and_cross_origin_credentials(self):
        handler = self.dt._VerifiedRedirects()
        req = urllib.request.Request("https://localhost/", headers={"authorization": "fixture"})
        for target in ("http://localhost/", "https://localhost:999/"):
            with self.subTest(target=target), self.assertRaises(self.dt._BlockedRedirect):
                handler.redirect_request(req, None, 302, "Found", {}, target)

    @unittest.skipUnless(shutil.which("openssl"), "OpenSSL needed for the loopback TLS fixture")
    def test_real_tls_unknown_root_trusted_chain_and_name_mismatch(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                self.send_response(404 if self.path == "/missing" else 200)
                self.end_headers()
                self.wfile.write(b"fixture")

        with tempfile.TemporaryDirectory() as temp:
            key, cert = Path(temp) / "key.pem", Path(temp) / "cert.pem"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                            "-keyout", str(key), "-out", str(cert)], check=True, capture_output=True)
            with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(cert, key)
                server.socket = context.wrap_socket(server.socket, server_side=True)
                thread = Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    endpoint = f"https://localhost:{server.server_port}"
                    with patch.dict(os.environ, {"SSL_CERT_FILE": ""}):
                        unknown = self.dt.http_request(endpoint)
                        self.assertTrue(unknown["tls_verify_failed"])
                        self.assertEqual(unknown["error_kind"], "tls_certificate")
                    with patch.dict(os.environ, {"SSL_CERT_FILE": str(cert)}):
                        self.assertEqual(self.dt.http_request(endpoint)["body"], "fixture")
                        missing = self.dt.http_request(endpoint + "/missing")
                        self.assertEqual((missing["status"], missing["error_kind"]), (404, "http_status"))
                        bad_name = self.dt.http_request(endpoint.replace("localhost", "127.0.0.1"))
                        self.assertEqual(bad_name["error_kind"], "tls_certificate")
                    self.assertTrue(ssl.create_default_context().check_hostname)
                finally:
                    server.shutdown()
                    thread.join()
