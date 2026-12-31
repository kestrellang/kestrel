"""A minimal flock registry for the tests in this directory: stores what
`flock publish` PUTs and serves it back.

  PUT /api/v1/packages/<org>/<pkg>/<version>           store the archive
  PUT /api/v1/packages/<org>/<pkg>/<version>/docs      accepted, ignored
  GET /api/v1/packages/<org>/<pkg>                     {"versions": [...], "description": ..., "kestrel_requirements": {...}}
  GET /api/v1/packages/<org>/<pkg>/<version>           checksum + archive_url
  GET /api/v1/packages/<org>/<pkg>/<version>/download  the archive
  GET /api/v1/packages?q=<text>                        {"packages": [{org, name, description, latest_version}]}
  POST /test/tamper/<org>/<pkg>/<version>              flip a byte of the stored archive

<pkg> may be two segments (images/jpeg), as in flock-registry: a version starts
with a digit, so a second segment that starts with a letter is part of the name.
A manifest's `renamed-from` hides the old name from search and gives its details
a `renamed_to`.

Publishing needs `Authorization: Bearer test-token`. Prints its port, then
serves until killed.
"""
import hashlib
import http.server
import io
import json
import tarfile
import urllib.parse

archives = {}
renamed = {}  # (org, old name) -> new name


def manifest_field(archive, key):
    """A [package] string field from flock.toml inside a .tar.gz archive."""
    try:
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as tar:
            text = tar.extractfile("./flock.toml").read().decode()
    except Exception:
        return ""
    for line in text.splitlines():
        name = line.split("=", 1)[0].strip()
        if name == key and "=" in line:
            return line.split("=", 1)[1].strip().strip('"')
    return ""


def description(archive):
    return manifest_field(archive, "description")


def version_key(v):
    return tuple(int(x) if x.isdigit() else 0 for x in v.split("-")[0].split("."))


class Handler(http.server.BaseHTTPRequestHandler):
    def parts(self):
        p = urllib.parse.urlparse(self.path).path.strip("/").split("/")[3:]
        if len(p) > 2 and p[2][:1].isalpha():
            p[1:3] = [p[1] + "/" + p[2]]
        return p

    def reply(self, code, body, kind="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Authorization") != "Bearer test-token":
            return self.reply(401, b'{"error": "bad token"}')
        p = self.parts()
        if len(p) == 3:
            if tuple(p) in archives:
                return self.reply(409, b'{"error": "version exists"}')
            archives[tuple(p)] = body
            old = manifest_field(body, "renamed-from")
            if old:
                renamed[(p[0], old)] = p[1]
        self.reply(200, b'{"ok": true}')

    def do_POST(self):
        p = urllib.parse.urlparse(self.path).path.strip("/").split("/")
        if p[:2] == ["test", "tamper"]:
            key = tuple(p[2:5])
            data = bytearray(archives[key])
            data[-10] ^= 0xFF
            archives[key] = bytes(data)
            return self.reply(200, b"{}")
        self.reply(404, b"{}")

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        if url.path == "/api/v1/packages":
            q = urllib.parse.parse_qs(url.query).get("q", [""])[0].lower()
            newest = {}
            for (o, n, v) in archives:
                name = o + "/" + n
                if name not in newest or version_key(v) > version_key(newest[name]):
                    newest[name] = v
            found = []
            for name, v in sorted(newest.items()):
                o, n = name.split("/", 1)
                if (o, n) in renamed:
                    continue
                d = description(archives[(o, n, v)])
                # Like the real registry: package name (not org) or description.
                if q in n.lower() or q in d.lower():
                    found.append({"org": o, "name": n, "description": d, "latest_version": v})
            return self.reply(200, json.dumps({"packages": found}).encode())
        p = self.parts()
        if len(p) == 2:
            versions = sorted([v for (o, n, v) in archives if (o, n) == tuple(p)], key=version_key)
            if not versions:
                return self.reply(404, b"{}")
            d = description(archives[(p[0], p[1], versions[-1])])
            # Like flock-registry: requirements only for versions that declare one.
            reqs = {}
            for v in versions:
                k = manifest_field(archives[(p[0], p[1], v)], "kestrel")
                if k:
                    reqs[v] = k
            body = {"versions": versions, "description": d, "license": "MIT", "kestrel_requirements": reqs}
            if tuple(p) in renamed:
                body["renamed_to"] = renamed[tuple(p)]
            return self.reply(200, json.dumps(body).encode())
        key = tuple(p[:3])
        if key not in archives:
            return self.reply(404, b"{}")
        if len(p) == 3:
            meta = {
                "checksum": "sha256:" + hashlib.sha256(archives[key]).hexdigest(),
                "archive_url": url.path + "/download",
            }
            return self.reply(200, json.dumps(meta).encode())
        self.reply(200, archives[key], "application/gzip")

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()
