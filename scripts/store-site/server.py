#!/usr/bin/env python3
"""The App Store screenshots' made-up web (docs/app-store-submission.md, "Screenshots").

An HTTP CONNECT proxy on this Mac's loopback that serves the sites in scripts/store-site/sites/
(one folder per host, all under the reserved .example domain) over TLS, with a certificate made
by scripts/store-shots.sh and trusted only by the claimed set's simulator (where it stays in
that device's data until the next reset wipes it). Plain points its web views here in Debug
isolated runs with `-PlainDemoProxy <port>` (WebEngine/DemoProxy.swift). Every other host is
refused: the screenshots never reach the real web.

    python3 -I scripts/store-site/server.py <port> <cert.pem> <key.pem>
"""
import mimetypes
import os
import socket
import ssl
import sys
import threading

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sites")


def serve_http(conn, host):
    """Answers HTTP/1.1 requests on an open (TLS) connection for one host until it closes."""
    buf = b""
    while True:
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(65536)
            if not chunk:
                return
            buf += chunk
        head, buf = buf.split(b"\r\n\r\n", 1)
        lines = head.decode("latin-1").split("\r\n")
        parts = lines[0].split(" ")
        path = parts[1] if len(parts) > 1 else "/"
        length = 0
        for line in lines[1:]:
            if line.lower().startswith("content-length:"):
                length = int(line.split(":", 1)[1].strip() or 0)
        while len(buf) < length:
            chunk = conn.recv(65536)
            if not chunk:
                return
            buf += chunk
        buf = buf[length:]
        path = path.split("?", 1)[0].split("#", 1)[0]
        if path.endswith("/"):
            path += "index.html"
        site = os.path.join(ROOT, host)
        file = os.path.normpath(os.path.join(site, path.lstrip("/")))
        if file.startswith(site + os.sep) and os.path.isfile(file):
            with open(file, "rb") as f:
                body = f.read()
            kind = mimetypes.guess_type(file)[0] or "application/octet-stream"
            if kind.startswith("text/") or kind.endswith("svg+xml"):
                kind += "; charset=utf-8"
            status = "200 OK"
        else:
            body, kind, status = b"Not found", "text/plain", "404 Not Found"
        conn.sendall((f"HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nContent-Length: {len(body)}\r\n"
                      "Cache-Control: no-store\r\n\r\n").encode() + body)


def handle(client, context):
    try:
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = client.recv(4096)
            if not chunk:
                return
            head += chunk
        request = head.split(b"\r\n", 1)[0].decode("latin-1").split(" ")
        if len(request) < 2 or request[0] != "CONNECT":
            client.sendall(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
            return
        host = request[1].rsplit(":", 1)[0].lower()
        if not os.path.isdir(os.path.join(ROOT, host)):
            client.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            return
        client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        with context.wrap_socket(client, server_side=True) as tls:
            serve_http(tls, host)
    except (OSError, ssl.SSLError):
        pass
    finally:
        try:
            client.close()
        except OSError:
            pass


def main():
    port, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    context = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    context.load_cert_chain(cert, key)
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port))
    listener.listen(64)
    print(f"store-site: 127.0.0.1:{port}", flush=True)
    while True:
        client, _ = listener.accept()
        threading.Thread(target=handle, args=(client, context), daemon=True).start()


if __name__ == "__main__":
    main()
