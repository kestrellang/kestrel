"""An identity provider for the jwks checks. Prints its address and a token,
then serves until killed. The key pair is the one of RFC 8037 appendix A, and
the token is signed with openssl, whose path is the only argument.
"""
import base64
import http.server
import json
import subprocess
import sys
import tempfile

SEED = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
KEYS = {"keys": [{"kty": "OKP", "crv": "Ed25519", "kid": "k", "x": "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"}]}


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def sign(message):
    der = bytes.fromhex("302e020100300506032b657004220420") + SEED
    with tempfile.NamedTemporaryFile() as key, tempfile.NamedTemporaryFile() as text:
        key.write(der)
        key.flush()
        text.write(message)
        text.flush()
        return subprocess.run(
            [sys.argv[1], "pkeyutl", "-sign", "-rawin", "-keyform", "DER", "-inkey", key.name, "-in", text.name],
            check=True, capture_output=True).stdout


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = {"/keys": KEYS, "/.well-known/openid-configuration": {"issuer": address, "jwks_uri": address + "/keys"}}.get(self.path)
        self.send_response(302 if self.path == "/moved" else 200 if body else 404)
        if self.path == "/moved":
            self.send_header("Location", "/keys")
        data = json.dumps(body).encode()
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
address = "http://127.0.0.1:%d" % server.server_port
head = encode(json.dumps({"alg": "EdDSA", "kid": "k"}).encode())
body = encode(json.dumps({"iss": address, "sub": "ana", "exp": 4102444800}).encode())
signing_input = head + "." + body
print(address, signing_input + "." + encode(sign(signing_input.encode())), flush=True)
server.serve_forever()
