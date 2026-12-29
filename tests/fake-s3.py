"""Fake S3 bucket for tests/destinations.sh: a deposit key that can only write, on a locked bucket.

Usage: python3 -I fake-s3.py PORT LOG DIR MODE_FILE

It is used as an HTTP proxy (http_proxy), so that any endpoint and bucket.endpoint name work without DNS.
Every request is logged (one line each), so that the tests can prove what Hedgii never sends. Reading,
listing and deleting are refused, as they are with the real key. MODE_FILE holds the current behaviour,
read at each request: ok, denied, cut (connection lost during the upload), corrupt (one byte changed on
the way), lost (the object is stored, the answer never arrives).
"""
import base64
import hashlib
import os
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

PORT, LOG, DIR, MODE_FILE = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
LOCK = threading.Lock()
PARTS = {}


def mode():
    with open(MODE_FILE) as file:
        return file.read().strip()


class Bucket(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def record(self, what):
        headers = ",".join(sorted(k.lower() for k in self.headers if "object-lock" in k.lower())) or "none"
        with LOCK, open(LOG, "a") as file:
            file.write(f"{what} {unquote(self.path)} class={self.headers.get('x-amz-storage-class', '-')} "
                       f"md5={'yes' if self.headers.get('Content-MD5') else 'no'} lock={headers}\n")

    def answer(self, code, body="", **headers):
        body = body.encode()
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def refuse(self, code=403, name="AccessDenied"):
        self.answer(code, f"<Error><Code>{name}</Code><Message>{name}</Message></Error>")

    def hang_up(self):
        self.close_connection = True
        self.connection.close()

    def read_only_or_worse(self):
        self.record(self.command)
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.refuse()

    do_GET = do_HEAD = do_DELETE = read_only_or_worse

    def store(self, url, data):
        bucket = "bucket" if url.netloc.startswith("bucket.") else ""    # or in the path
        path = os.path.join(DIR, bucket, unquote(url.path).lstrip("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as file:
            file.write(data)

    def do_PUT(self):
        now, url = mode(), urlsplit(self.path)
        self.record("PUT")
        size = int(self.headers.get("Content-Length") or 0)
        if now == "cut":
            self.rfile.read(size // 2)
            return self.hang_up()
        data = self.rfile.read(size)
        if now == "denied":
            return self.refuse()
        if now == "corrupt":
            data = bytes([data[0] ^ 1]) + data[1:]
        md5 = hashlib.md5(data)
        if base64.b64encode(md5.digest()).decode() != self.headers.get("Content-MD5"):
            return self.refuse(400, "BadDigest")
        number = re.search(r"partNumber=(\d+)", url.query)
        if number:
            with LOCK:
                PARTS[int(number.group(1))] = data
        else:
            self.store(url, data)
        if now == "lost":
            return self.hang_up()
        self.answer(200, ETag=f'"{md5.hexdigest()}"')

    def do_POST(self):
        url = urlsplit(self.path)
        self.record("POST")
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if mode() == "denied":
            return self.refuse()
        if "uploadId" not in parse_qs(url.query):
            PARTS.clear()
            return self.answer(200, "<InitiateMultipartUploadResult><UploadId>1</UploadId></InitiateMultipartUploadResult>")
        parts = [PARTS[number] for number in sorted(PARTS)]
        self.store(url, b"".join(parts))
        etag = hashlib.md5(b"".join(hashlib.md5(part).digest() for part in parts)).hexdigest()
        self.answer(200, f"<CompleteMultipartUploadResult><ETag>\"{etag}-{len(parts)}\"</ETag></CompleteMultipartUploadResult>")


ThreadingHTTPServer(("127.0.0.1", PORT), Bucket).serve_forever()
