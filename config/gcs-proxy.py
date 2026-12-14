"""Tiny read-only HTTP proxy: serves a private GCS nix binary cache to a local nix.

Uses the VM service account token from the Compute Engine metadata server.
"""
import http.server
import json
import sys
import threading
import time
import urllib.error
import urllib.request

BUCKET = sys.argv[1]
PREFIX = sys.argv[2].strip("/")
PORT = int(sys.argv[3])

_lock = threading.Lock()
_token = {"value": "", "exp": 0.0}


def token():
    with _lock:
        if time.time() > _token["exp"] - 60:
            req = urllib.request.Request(
                "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token",
                headers={"Metadata-Flavor": "Google"},
            )
            data = json.load(urllib.request.urlopen(req, timeout=10))
            _token["value"] = data["access_token"]
            _token["exp"] = time.time() + data["expires_in"]
        return _token["value"]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _proxy(self, method):
        url = "https://storage.googleapis.com/%s/%s/%s" % (BUCKET, PREFIX, self.path.lstrip("/"))
        req = urllib.request.Request(url, method=method, headers={"Authorization": "Bearer " + token()})
        try:
            resp = urllib.request.urlopen(req, timeout=120)
        except urllib.error.HTTPError as e:
            self.send_response(e.code)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        length = resp.headers.get("Content-Length")
        if length is not None:
            self.send_header("Content-Length", length)
        self.send_header("Content-Type", resp.headers.get("Content-Type", "application/octet-stream"))
        self.end_headers()
        if method == "GET":
            while True:
                chunk = resp.read(1 << 20)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def do_GET(self):
        self._proxy("GET")

    def do_HEAD(self):
        self._proxy("HEAD")

    def log_message(self, fmt, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
