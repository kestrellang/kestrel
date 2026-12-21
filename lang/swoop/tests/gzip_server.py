"""Serves one page in several Content-Encodings for swoop's tests.

GET /plain, /gzip, /deflate, /raw-deflate, /stacked, /corrupt, /br and
/corrupt-br send the same page encoded that way; /unknown claims an
encoding nobody decodes. /echo-accept returns the request's Accept-Encoding
header. The /br pages need python's `brotli` module. Prints the port, then
serves until killed.
"""
import gzip
import http.server
import sys
import zlib

try:
    import brotli
except ImportError:
    brotli = None

PAGE = "".join("line %d of a gzip-served page\n" % i for i in range(2000)).encode()


def raw_deflate(data):
    c = zlib.compressobj(6, zlib.DEFLATED, -15)
    return c.compress(data) + c.flush()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body, encoding = PAGE, None
        if self.path == "/gzip":
            body, encoding = gzip.compress(PAGE), "gzip"
        elif self.path == "/deflate":
            body, encoding = zlib.compress(PAGE), "deflate"
        elif self.path == "/raw-deflate":
            body, encoding = raw_deflate(PAGE), "deflate"
        elif self.path == "/stacked":
            body, encoding = gzip.compress(zlib.compress(PAGE)), "deflate, gzip"
        elif self.path == "/corrupt":
            packed = bytearray(gzip.compress(PAGE))
            packed[-6] ^= 0xFF
            body, encoding = bytes(packed), "gzip"
        elif self.path == "/br" and brotli:
            body, encoding = brotli.compress(PAGE), "br"
        elif self.path == "/corrupt-br" and brotli:
            body, encoding = b"not really brotli", "br"
        elif self.path == "/unknown":
            body, encoding = PAGE, "compress"
        elif self.path == "/echo-accept":
            body = (self.headers.get("Accept-Encoding") or "<none>").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        if encoding:
            self.send_header("Content-Encoding", encoding)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
