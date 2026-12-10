#!/usr/bin/env python3
"""Stands in for an HTTP cache: answers every request with a 301 to https://<Host>/ on a kept-alive connection and
appends each request line to LOG. Binds a free port on 127.0.0.1 and writes it to PORTFILE.
usage: fakecache.py LOG PORTFILE"""
import socketserver, sys

log_path, port_path = sys.argv[1:3]


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        while True:
            line = self.rfile.readline()
            if not line.strip():
                return
            host = ""
            while (header := self.rfile.readline()).strip():
                if header.lower().startswith(b"host:"):
                    host = header.split(b":", 1)[1].strip().decode()
            with open(log_path, "a") as log:
                log.write(line.decode().strip() + "\n")
            self.wfile.write(f"HTTP/1.1 301 Moved Permanently\r\nLocation: https://{host}/\r\nContent-Length: 0\r\n\r\n".encode())


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True


with Server(("127.0.0.1", 0), Handler) as server:
    open(port_path, "w").write(str(server.server_address[1]))
    server.serve_forever()
