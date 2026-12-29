"""Two HTTPS servers for swoop's tests, on free ports, which it prints.

Arguments: certificate and key of the first, then of the second. Serves until
killed.
"""
import http.server
import ssl
import sys
import threading


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


class Server(http.server.HTTPServer):
    def handle_error(self, request, client_address):
        pass  # The client hangs up on the certificate it refuses.


servers = []
for cert, key in (sys.argv[1:3], sys.argv[3:5]):
    server = Server(("127.0.0.1", 0), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    servers.append(server)
print(*(server.server_port for server in servers), flush=True)
for server in servers:
    threading.Thread(target=server.serve_forever).start()
