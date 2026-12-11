#!/usr/bin/env python3
"""A local HTTPS/1.1 server standing in for a secret host. Echoes what it received back in a JSON body and in an
X-Echo-Key response header (the x-api-key it saw), and appends one JSON line per request to LOG.
usage: tlsserver.py CERT KEY LOG PORTFILE"""
import gzip, http.server, json, ssl, sys, time

cert, key, log_path, port_path = sys.argv[1:5]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_any(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode(errors="replace")
        seen = {k.lower(): v for k, v in self.headers.items()}
        entry = {"method": self.command, "path": self.path, "headers": seen, "body": body}
        with open(log_path, "a") as log:
            log.write(json.dumps(entry) + "\n")
        out = json.dumps(entry).encode()
        if self.path.startswith("/split/"):
            # the value cut by a read boundary n bytes into it
            n = int(self.path.split("/")[2])
            out = b"echo=" + seen.get("x-api-key", "").encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out[: 5 + n])
            self.wfile.flush()
            time.sleep(0.05)
            self.wfile.write(out[5 + n :])
            return
        if self.path == "/ends-s":
            # keep-alive response whose last byte starts the value: the scrub must not hold it back for good
            out = b"echo ok, thanks"
            self.send_response(200)
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        self.send_response(200)
        if self.path == "/gzip" and "gzip" in seen.get("accept-encoding", ""):
            out = gzip.compress(out)
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Type", "application/json")
        self.send_header("X-Echo-Key", seen.get("x-api-key", ""))
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    do_GET = do_POST = do_PUT = handle_any

    def log_message(self, *args):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
context.set_alpn_protocols(["http/1.1"])
with Server(("127.0.0.1", 0), Handler) as server:
    server.socket = context.wrap_socket(server.socket, server_side=True)
    open(port_path, "w").write(str(server.server_address[1]))
    server.serve_forever()
