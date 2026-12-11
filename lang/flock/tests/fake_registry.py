"""A minimal flock registry for tests/publish_install.sh: stores what
`flock publish` PUTs and serves it back to `flock build`.

  PUT /api/v1/packages/<org>/<pkg>/<version>           store the archive
  PUT /api/v1/packages/<org>/<pkg>/<version>/docs      accepted, ignored
  GET /api/v1/packages/<org>/<pkg>                     {"versions": [...]}
  GET /api/v1/packages/<org>/<pkg>/<version>           checksum + archive_url
  GET /api/v1/packages/<org>/<pkg>/<version>/download  the archive

Prints its port, then serves until killed.
"""
import hashlib
import http.server
import json

archives = {}


class Handler(http.server.BaseHTTPRequestHandler):
    def parts(self):
        return self.path.strip("/").split("/")[3:]

    def reply(self, code, body, kind="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        p = self.parts()
        if len(p) == 3:
            archives[tuple(p)] = body
        self.reply(200, b'{"ok": true}')

    def do_GET(self):
        p = self.parts()
        if len(p) == 2:
            versions = [v for (o, n, v) in archives if (o, n) == tuple(p)]
            return self.reply(200, json.dumps({"versions": versions}).encode())
        key = tuple(p[:3])
        if key not in archives:
            return self.reply(404, b"{}")
        if len(p) == 3:
            meta = {
                "checksum": "sha256:" + hashlib.sha256(archives[key]).hexdigest(),
                "archive_url": self.path + "/download",
            }
            return self.reply(200, json.dumps(meta).encode())
        self.reply(200, archives[key], "application/gzip")

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
