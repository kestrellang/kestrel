#!/usr/bin/env python3
"""A stand-in for GitHub's releases API, for jessup's tests.

Serves the releases under ROOT (argv[1]): every directory ROOT/<tag>/ is a
release whose files are its assets, and ROOT/<tag>/published (one line,
ISO 8601) is its publication time. Releases are listed newest first. The
listing gives each asset a `digest` the way GitHub does; an asset with a
sibling `<name>.bad-digest` file gets a wrong one, and one with
`<name>.no-digest` gets none. Downloads redirect once, like GitHub's CDN.

Prints the port it listens on, then serves until killed.
"""
import hashlib, http.server, json, os, sys

ROOT = sys.argv[1]


def release(tag, base):
    folder = os.path.join(ROOT, tag)
    published = open(os.path.join(folder, "published")).read().strip()
    assets = []
    for name in sorted(os.listdir(folder)):
        if name == "published" or name.endswith((".bad-digest", ".no-digest")):
            continue
        data = open(os.path.join(folder, name), "rb").read()
        asset = {"name": name, "browser_download_url": f"{base}/download/{tag}/{name}"}
        if os.path.exists(os.path.join(folder, name + ".bad-digest")):
            asset["digest"] = "sha256:" + "0" * 64
        elif not os.path.exists(os.path.join(folder, name + ".no-digest")):
            asset["digest"] = "sha256:" + hashlib.sha256(data).hexdigest()
        assets.append(asset)
    return {"tag_name": tag, "published_at": published, "assets": assets}


def releases(base):
    tags = [t for t in os.listdir(ROOT) if os.path.isdir(os.path.join(ROOT, t))]
    found = [release(t, base) for t in tags]
    return sorted(found, key=lambda r: r["published_at"], reverse=True)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, body, kind="application/json", headers=()):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        base = f"http://127.0.0.1:{self.server.server_port}"
        path = self.path.split("?")[0]
        if path == "/releases":
            return self.send(200, json.dumps(releases(base)).encode())
        if path == "/releases/latest":
            stable = [r for r in releases(base) if r["tag_name"] not in ("nightly", "beta")]
            if not stable:
                return self.send(404, b"{}")
            return self.send(200, json.dumps(stable[0]).encode())
        if path.startswith("/releases/tags/"):
            tag = path[len("/releases/tags/"):]
            if not os.path.isdir(os.path.join(ROOT, tag)):
                return self.send(404, b"{}")
            return self.send(200, json.dumps(release(tag, base)).encode())
        if path.startswith("/download/"):
            return self.send(302, b"", headers=[("Location", "/files/" + path[len("/download/"):])])
        if path.startswith("/files/"):
            file = os.path.join(ROOT, path[len("/files/"):])
            if os.path.isfile(file):
                return self.send(200, open(file, "rb").read(), "application/octet-stream")
        self.send(404, b"{}")


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
