#!/usr/bin/env python3
"""A tiny S3-compatible server for the S3 provider tests (FEAT-9a). Standard library only.

Path-style requests only, no authentication. Objects are files under DATA/<bucket>/, named by
the percent-encoded key, so tests can seed and inspect them directly.

    python3 -I scripts/fake_s3.py DATA [--deny-list-buckets]

Listens on 127.0.0.1 on a free port and prints "PORT <n>" once ready.
"""
import base64
import hashlib
import os
import sys
import threading
import uuid
import xml.etree.ElementTree as ET
from email.utils import formatdate
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlsplit
from xml.sax.saxutils import escape

NS = "http://s3.amazonaws.com/doc/2006-03-01/"
LOCK = threading.Lock()
UPLOADS = {}  # upload id -> (bucket, key, {part number: bytes})


def iso(ts):
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


class Store:
    def __init__(self, root):
        self.root = root

    def bucket_dir(self, bucket):
        return os.path.join(self.root, bucket)

    def has_bucket(self, bucket):
        return bucket not in ("", ".", "..") and "/" not in bucket and os.path.isdir(self.bucket_dir(bucket))

    def path(self, bucket, key):
        return os.path.join(self.bucket_dir(bucket), quote(key, safe=""))

    def keys(self, bucket):
        return sorted(unquote(n) for n in os.listdir(self.bucket_dir(bucket)))

    def read(self, bucket, key):
        try:
            with open(self.path(bucket, key), "rb") as f:
                return f.read()
        except FileNotFoundError:
            return None

    def write(self, bucket, key, data):
        tmp = self.path(bucket, key) + ".part-" + uuid.uuid4().hex
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, self.path(bucket, key))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    store = None
    deny_list_buckets = False

    def log_message(self, *args):
        pass

    # MARK: plumbing

    def parse(self):
        parts = urlsplit(self.path)
        query = {k: v[0] for k, v in parse_qs(parts.query, keep_blank_values=True).items()}
        path = unquote(parts.path)
        bucket, _, key = path.lstrip("/").partition("/")
        return bucket, key, query

    def body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            data = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    break
                data += self.rfile.read(size)
                self.rfile.readline()
        else:
            data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if "aws-chunked" in self.headers.get("Content-Encoding", ""):
            data = self.dechunk(data)
        return data

    @staticmethod
    def dechunk(data):
        out, i = b"", 0
        while i < len(data):
            end = data.index(b"\r\n", i)
            size = int(data[i:end].split(b";")[0], 16)
            i = end + 2
            if size == 0:
                break
            out += data[i:i + size]
            i += size + 2
        return out

    def reply(self, status, body=b"", headers=None):
        if isinstance(body, str):
            body = ('<?xml version="1.0" encoding="UTF-8"?>\n' + body).encode()
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if body and "Content-Type" not in (headers or {}):
            self.send_header("Content-Type", "application/xml")
        if self.command == "HEAD":
            if "Content-Length" not in (headers or {}):
                self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if "Content-Length" not in (headers or {}):
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def error(self, status, code, message):
        self.reply(status, f"<Error><Code>{code}</Code><Message>{escape(message)}</Message></Error>")

    def object_headers(self, bucket, key, data):
        st = os.stat(self.store.path(bucket, key))
        return {"ETag": '"%s"' % hashlib.md5(data).hexdigest(),
                "Last-Modified": formatdate(st.st_mtime, usegmt=True),
                "Content-Length": str(len(data))}

    # MARK: verbs

    def do_GET(self):
        bucket, key, q = self.parse()
        if not bucket:
            return self.list_buckets()
        if not self.store.has_bucket(bucket):
            return self.error(404, "NoSuchBucket", "The specified bucket does not exist")
        if not key:
            if "location" in q:
                return self.reply(200, f'<LocationConstraint xmlns="{NS}"></LocationConstraint>')
            return self.list_objects(bucket, q)
        data = self.store.read(bucket, key)
        if data is None:
            return self.error(404, "NoSuchKey", "The specified key does not exist.")
        if "tagging" in q:
            return self.reply(200, f'<Tagging xmlns="{NS}"><TagSet></TagSet></Tagging>')
        headers = self.object_headers(bucket, key, data)
        headers["Content-Type"] = "binary/octet-stream"
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes="):
            a, _, b = rng[6:].partition("-")
            if not data or int(a) >= len(data):
                return self.error(416, "InvalidRange", "The requested range is not satisfiable")
            b = min(int(b) if b else len(data) - 1, len(data) - 1)
            part = data[int(a):b + 1]
            headers["Content-Range"] = f"bytes {a}-{b}/{len(data)}"
            headers["Content-Length"] = str(len(part))
            return self.reply(206, part, headers)
        self.reply(200, data, headers)

    def do_HEAD(self):
        bucket, key, _ = self.parse()
        if not self.store.has_bucket(bucket):
            return self.reply(404)
        if not key:
            return self.reply(200)
        data = self.store.read(bucket, key)
        if data is None:
            return self.reply(404)
        self.reply(200, b"", self.object_headers(bucket, key, data))

    def do_PUT(self):
        bucket, key, q = self.parse()
        if not key:
            body = self.body()
            os.makedirs(self.store.bucket_dir(bucket), exist_ok=True)
            return self.reply(200)
        if not self.store.has_bucket(bucket):
            self.body()
            return self.error(404, "NoSuchBucket", "The specified bucket does not exist")
        source = self.headers.get("x-amz-copy-source")
        if "uploadId" in q:
            body = self.body()
            with LOCK:
                upload = UPLOADS.get(q["uploadId"])
            if upload is None:
                return self.error(404, "NoSuchUpload", "The specified upload does not exist.")
            if source:
                data = self.copy_source(source)
                if data is None:
                    return self.error(404, "NoSuchKey", "The specified key does not exist.")
                rng = self.headers.get("x-amz-copy-source-range")
                if rng:
                    a, _, b = rng[6:].partition("-")
                    data = data[int(a):int(b) + 1]
                upload[2][int(q["partNumber"])] = data
                etag = hashlib.md5(data).hexdigest()
                return self.reply(200, f"<CopyPartResult><ETag>\"{etag}\"</ETag>"
                                       f"<LastModified>{iso(0)}</LastModified></CopyPartResult>")
            upload[2][int(q["partNumber"])] = body
            return self.reply(200, b"", {"ETag": '"%s"' % hashlib.md5(body).hexdigest()})
        if source:
            self.body()
            data = self.copy_source(source)
            if data is None:
                return self.error(404, "NoSuchKey", "The specified key does not exist.")
            self.store.write(bucket, key, data)
            etag = hashlib.md5(data).hexdigest()
            return self.reply(200, f"<CopyObjectResult><ETag>\"{etag}\"</ETag>"
                                   f"<LastModified>{iso(os.stat(self.store.path(bucket, key)).st_mtime)}</LastModified>"
                                   f"</CopyObjectResult>")
        data = self.body()
        self.store.write(bucket, key, data)
        self.reply(200, b"", {"ETag": '"%s"' % hashlib.md5(data).hexdigest()})

    def copy_source(self, source):
        src = unquote(source.split("?")[0]).lstrip("/")
        b, _, k = src.partition("/")
        if not self.store.has_bucket(b):
            return None
        return self.store.read(b, k)

    def do_POST(self):
        bucket, key, q = self.parse()
        body = self.body()
        if not self.store.has_bucket(bucket):
            return self.error(404, "NoSuchBucket", "The specified bucket does not exist")
        if "delete" in q and not key:
            deleted = []
            for obj in ET.fromstring(body).iter():
                if obj.tag.endswith("Key"):
                    try:
                        os.remove(self.store.path(bucket, obj.text or ""))
                    except FileNotFoundError:
                        pass
                    deleted.append(obj.text or "")
            items = "".join(f"<Deleted><Key>{escape(k)}</Key></Deleted>" for k in deleted)
            return self.reply(200, f'<DeleteResult xmlns="{NS}">{items}</DeleteResult>')
        if "uploads" in q:
            upload_id = uuid.uuid4().hex
            with LOCK:
                UPLOADS[upload_id] = (bucket, key, {})
            return self.reply(200, f'<InitiateMultipartUploadResult xmlns="{NS}"><Bucket>{escape(bucket)}</Bucket>'
                                   f"<Key>{escape(key)}</Key><UploadId>{upload_id}</UploadId>"
                                   f"</InitiateMultipartUploadResult>")
        if "uploadId" in q:
            with LOCK:
                upload = UPLOADS.pop(q["uploadId"], None)
            if upload is None:
                return self.error(404, "NoSuchUpload", "The specified upload does not exist.")
            data = b"".join(upload[2][n] for n in sorted(upload[2]))
            self.store.write(bucket, key, data)
            etag = hashlib.md5(data).hexdigest()
            return self.reply(200, f'<CompleteMultipartUploadResult xmlns="{NS}"><Location>/{escape(bucket)}/{escape(key)}'
                                   f"</Location><Bucket>{escape(bucket)}</Bucket><Key>{escape(key)}</Key>"
                                   f"<ETag>\"{etag}-{len(upload[2])}\"</ETag></CompleteMultipartUploadResult>")
        self.error(400, "InvalidRequest", "Unsupported POST")

    def do_DELETE(self):
        bucket, key, q = self.parse()
        if "uploadId" in q:
            with LOCK:
                UPLOADS.pop(q["uploadId"], None)
            return self.reply(204)
        if not self.store.has_bucket(bucket):
            return self.error(404, "NoSuchBucket", "The specified bucket does not exist")
        try:
            os.remove(self.store.path(bucket, key))
        except FileNotFoundError:
            pass
        self.reply(204)

    # MARK: listings

    def list_buckets(self):
        if self.deny_list_buckets:
            return self.error(403, "AccessDenied", "Access Denied")
        names = sorted(n for n in os.listdir(self.store.root) if os.path.isdir(os.path.join(self.store.root, n)))
        items = "".join(f"<Bucket><Name>{escape(n)}</Name><CreationDate>{iso(0)}</CreationDate></Bucket>"
                        for n in names)
        self.reply(200, f'<ListAllMyBucketsResult xmlns="{NS}"><Owner><ID>test</ID><DisplayName>test</DisplayName>'
                        f"</Owner><Buckets>{items}</Buckets></ListAllMyBucketsResult>")

    def list_objects(self, bucket, q):
        prefix, delim = q.get("prefix", ""), q.get("delimiter", "")
        max_keys = int(q.get("max-keys") or 1000)
        url = q.get("encoding-type") == "url"
        enc = (lambda s: quote(s, safe="/")) if url else escape
        after = q.get("start-after", "")
        token = q.get("continuation-token")
        if token:
            after = base64.urlsafe_b64decode(token.encode()).decode()
        contents, prefixes, count, last, truncated = [], [], 0, None, False
        for key in self.store.keys(bucket):
            if not key.startswith(prefix):
                continue
            name, rolled = key, False
            if delim:
                cut = key.find(delim, len(prefix))
                if cut >= 0:
                    name, rolled = key[:cut + len(delim)], True
            if name <= after or (prefixes and prefixes[-1] == name):
                continue
            if count == max_keys:
                truncated = True
                break
            count += 1
            last = name
            if rolled:
                prefixes.append(name)
            else:
                data = self.store.read(bucket, key) or b""
                st = os.stat(self.store.path(bucket, key))
                contents.append(f"<Contents><Key>{enc(key)}</Key><LastModified>{iso(st.st_mtime)}</LastModified>"
                                f"<ETag>\"{hashlib.md5(data).hexdigest()}\"</ETag><Size>{len(data)}</Size>"
                                f"<StorageClass>STANDARD</StorageClass></Contents>")
        xml = [f'<ListBucketResult xmlns="{NS}"><Name>{escape(bucket)}</Name><Prefix>{enc(prefix)}</Prefix>',
               f"<KeyCount>{count}</KeyCount><MaxKeys>{max_keys}</MaxKeys>"]
        if delim:
            xml.append(f"<Delimiter>{enc(delim)}</Delimiter>")
        if url:
            xml.append("<EncodingType>url</EncodingType>")
        xml.append(f"<IsTruncated>{'true' if truncated else 'false'}</IsTruncated>")
        if truncated:
            xml.append(f"<NextContinuationToken>{base64.urlsafe_b64encode(last.encode()).decode()}</NextContinuationToken>")
        if token:
            xml.append(f"<ContinuationToken>{escape(token)}</ContinuationToken>")
        xml += contents
        xml += [f"<CommonPrefixes><Prefix>{enc(p)}</Prefix></CommonPrefixes>" for p in prefixes]
        xml.append("</ListBucketResult>")
        self.reply(200, "".join(xml))


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], (ConnectionError, BrokenPipeError)):
            super().handle_error(request, client_address)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 1:
        sys.exit("usage: fake_s3.py DATA [--deny-list-buckets]")
    Handler.store = Store(os.path.abspath(args[0]))
    Handler.deny_list_buckets = "--deny-list-buckets" in sys.argv
    os.makedirs(Handler.store.root, exist_ok=True)
    server = Server(("127.0.0.1", 0), Handler)
    print(f"PORT {server.server_address[1]}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
