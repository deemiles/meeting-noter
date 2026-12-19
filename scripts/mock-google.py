#!/usr/bin/env python3
"""A local stand-in for Google OAuth and the Drive v3 endpoints Meeting Noter uses.

Drives the debug-only `--drive-selftest`:

    python3 scripts/mock-google.py 8765 &
    MEETINGNOTER_GOOGLE_ENDPOINT=http://127.0.0.1:8765 GOOGLE_CLIENT_ID=x GOOGLE_CLIENT_SECRET=y \
    MEETINGNOTER_HOME=<folder with a copied recording> .build/debug/MeetingNoter --drive-selftest

To exercise the unhappy paths it hands out an access token that is already expired, answers
one upload chunk with 503 and drops the connection on another, each exactly once.
"""
import hashlib
import json
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlparse

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
BASE = f"http://127.0.0.1:{PORT}"
FOLDER = "application/vnd.google-apps.folder"

lock = threading.Lock()
files = {"F_PICKED": {"name": "Picked folder", "mimeType": FOLDER, "parents": ["root"],
                      "content": b"", "trashed": False}}
sessions = {}
stats = {"downloads": 0, "injectedFailures": 0, "refreshes": 0, "chunks": 0}
injected = set()


def meta(file_id):
    f = files[file_id]
    return {"id": file_id, "name": f["name"], "mimeType": f["mimeType"],
            "md5Checksum": hashlib.md5(f["content"]).hexdigest(), "size": str(len(f["content"])),
            "webViewLink": f"https://drive.google.com/file/d/{file_id}/view", "trashed": f["trashed"]}


def new_file(name, mime, parents, content=b""):
    file_id = "F_" + uuid.uuid4().hex[:10]
    files[file_id] = {"name": name, "mimeType": mime, "parents": parents, "content": content, "trashed": False}
    return file_id


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def send(self, status, payload=None, headers=None, raw=None):
        data = raw if raw is not None else (json.dumps(payload).encode() if payload is not None else b"")
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        if payload is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        token = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
        if token == "tok-good":
            return True
        self.send(401, {"error": {"code": 401, "message": "Invalid Credentials"}})
        return False

    # --- routing -------------------------------------------------------------------------

    def do_GET(self):
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        path = url.path

        if path == "/_state":
            with lock:
                out = {fid: {"name": f["name"], "parents": f["parents"],
                             "md5": hashlib.md5(f["content"]).hexdigest(), "size": len(f["content"]),
                             "trashed": f["trashed"],
                             "content": f["content"].decode() if len(f["content"]) < 10000 and f["mimeType"] != FOLDER else None}
                       for fid, f in files.items()}
                return self.send(200, {"files": out, **{k: stats[k] for k in ("downloads", "injectedFailures", "refreshes")}})

        if path == "/o/oauth2/v2/auth":
            assert q.get("trigger_onepick") == "true" and q.get("code_challenge_method") == "S256"
            target = q["redirect_uri"] + "?" + urlencode(
                {"code": "code-1", "state": q["state"], "picked_file_ids": "F_PICKED", "scope": q["scope"]})
            return self.send(302, headers={"Location": target})

        if not self.authorized():
            return

        if path == "/drive/v3/about":
            return self.send(200, {"user": {"emailAddress": "selftest@example.com"}})

        if path.startswith("/drive/v3/files/"):
            file_id = path.rsplit("/", 1)[1]
            with lock:
                if file_id not in files:
                    return self.send(404, {"error": {"code": 404, "message": "File not found"}})
                if q.get("alt") == "media":
                    stats["downloads"] += 1
                    return self.send(200, raw=files[file_id]["content"],
                                     headers={"Content-Type": "application/octet-stream"})
                return self.send(200, meta(file_id))
        self.send(404, {"error": {"message": "no route " + path}})

    def do_POST(self):
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        path = url.path
        body = self.body()

        if path == "/token":
            form = {k: v[0] for k, v in parse_qs(body.decode()).items()}
            if form.get("grant_type") == "authorization_code":
                assert form.get("code") == "code-1" and form.get("code_verifier")
                # Already expired from the server's point of view: forces a refresh.
                return self.send(200, {"access_token": "tok-expired", "expires_in": 3600,
                                       "refresh_token": "refresh-1"})
            if form.get("grant_type") == "refresh_token" and form.get("refresh_token") == "refresh-1":
                stats["refreshes"] += 1
                return self.send(200, {"access_token": "tok-good", "expires_in": 3600})
            return self.send(400, {"error": "invalid_grant"})

        if path == "/revoke":
            return self.send(200, {})

        if not self.authorized():
            return

        with lock:
            if path == "/drive/v3/files":
                m = json.loads(body)
                file_id = new_file(m["name"], m.get("mimeType", ""), m.get("parents", ["root"]))
                return self.send(200, meta(file_id))

            if path == "/upload/drive/v3/files" and q.get("uploadType") == "multipart":
                boundary = self.headers["Content-Type"].split("boundary=")[1].encode()
                parts = [p for p in body.split(b"--" + boundary) if p.strip() not in (b"", b"--")]
                m = json.loads(parts[0].split(b"\r\n\r\n", 1)[1].strip())
                content = parts[1].split(b"\r\n\r\n", 1)[1][:-2]
                file_id = new_file(m["name"], "text/plain", m["parents"], content)
                return self.send(200, meta(file_id))

            if path == "/upload/drive/v3/files" and q.get("uploadType") == "resumable":
                m = json.loads(body)
                sid = uuid.uuid4().hex
                sessions[sid] = {"name": m["name"], "parents": m["parents"],
                                 "total": int(self.headers["X-Upload-Content-Length"]), "data": b""}
                return self.send(200, {}, headers={"Location": f"{BASE}/upload/session/{sid}"})
        self.send(404, {"error": {"message": "no route " + path}})

    def do_PATCH(self):
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        body = self.body()
        if not self.authorized():
            return
        file_id = url.path.rsplit("/", 1)[1]
        with lock:
            if file_id not in files:
                return self.send(404, {"error": {"code": 404, "message": "File not found"}})
            if q.get("uploadType") == "media":
                files[file_id]["content"] = body
            else:
                files[file_id].update(json.loads(body))
            return self.send(200, meta(file_id))

    def do_PUT(self):
        sid = urlparse(self.path).path.rsplit("/", 1)[1]
        session = sessions.get(sid)
        content_range = self.headers.get("Content-Range", "")
        length = int(self.headers.get("Content-Length") or 0)
        if session is None:
            self.body()
            return self.send(404, {"error": {"message": "session expired"}})

        def incomplete():
            received = len(session["data"])
            headers = {"Range": f"bytes=0-{received - 1}"} if received else {}
            return self.send(308, headers=headers)

        def complete():
            with lock:
                if "file_id" not in session:
                    session["file_id"] = new_file(session["name"], "video/quicktime",
                                                  session["parents"], session["data"])
                return self.send(200, meta(session["file_id"]))

        if content_range.startswith("bytes */"):
            self.body()
            return complete() if len(session["data"]) == session["total"] else incomplete()

        stats["chunks"] += 1
        chunk_no = stats["chunks"]
        if chunk_no == 2 and "503" not in injected:
            injected.add("503")
            stats["injectedFailures"] += 1
            self.body()
            return self.send(503, {"error": {"code": 503, "message": "Backend Error"}})
        if chunk_no == 4 and "drop" not in injected:
            injected.add("drop")
            stats["injectedFailures"] += 1
            self.rfile.read(min(length, 1024))
            self.close_connection = True
            self.connection.shutdown(2)
            return

        start = int(content_range.split(" ")[1].split("-")[0])
        data = self.rfile.read(length)
        if start != len(session["data"]):
            return self.send(400, {"error": {"message": f"bad offset {start} != {len(session['data'])}"}})
        session["data"] += data
        return complete() if len(session["data"]) == session["total"] else incomplete()


if __name__ == "__main__":
    print(f"mock google on {BASE}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
