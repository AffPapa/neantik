#!/usr/bin/env python3
"""Test only own loopback HTTPS, CONNECT and STUN destinations in system WKWebView.

No user profiles, trust stores, routes, proxies or resolver settings are modified.
The .invalid CONNECT target exercises hostname routing, not DNS packet isolation.
"""
import argparse
import collections
import http.server
import json
import select
import socket
import socketserver
import ssl
import subprocess
import tempfile
import threading
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
HOST = "127.0.0.1"
NAME = "neantik-lite-fixture.invalid"


def certs(root):
    config = root / "leaf.cnf"
    config.write_text(f"basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:{NAME},IP:{HOST}\n")

    def openssl(*args):
        subprocess.run(["/usr/bin/openssl", *args], cwd=root, check=True, capture_output=True, timeout=15)

    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-sha256",
            "-subj", "/CN=NeAntik disposable test root", "-keyout", "root.key", "-out", "root.pem",
            "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={NAME}",
            "-keyout", "leaf.key", "-out", "leaf.csr")
    openssl("x509", "-req", "-in", "leaf.csr", "-CA", "root.pem", "-CAkey", "root.key",
            "-CAcreateserial", "-days", "1", "-sha256", "-extfile", "leaf.cnf", "-out", "leaf.pem")
    openssl("x509", "-in", "root.pem", "-outform", "DER", "-out", "root.der")


def run(root, parent_sandbox=False):
    certs(root)
    counts = collections.Counter()
    mutex = threading.Lock()
    stop = threading.Event()

    def count(key):
        with mutex:
            counts[key] += 1

    class Origin(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            phase = self.path.removeprefix("/")
            if phase not in {"direct-before", "named-proxy", "literal-proxy",
                             "named-refused", "literal-refused", "named-disconnected",
                             "literal-disconnected", "direct-after"}:
                self.send_error(404)
                return
            body = b"<!doctype html><body>owned-https-fixture</body>"
            count(f"{self.server.lane}:{phase}")
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(root / "leaf.pem", root / "leaf.key")

    class HTTPSOrigin(http.server.ThreadingHTTPServer):
        def get_request(self):
            connection, address = super().get_request()
            connection.settimeout(4)
            count(f"{self.lane}:tcp")
            try:
                return context.wrap_socket(connection, server_side=True), address
            except OSError:
                connection.close()
                raise

    direct = HTTPSOrigin((HOST, 0), Origin)
    forwarded = HTTPSOrigin((HOST, 0), Origin)
    direct.lane, forwarded.lane = "direct", "forwarded"
    wanted = {f"{NAME}:{direct.server_port}", f"{HOST}:{direct.server_port}"}
    refusal = root / "proxy-refused"

    class Connect(socketserver.StreamRequestHandler):
        def handle(self):
            self.connection.settimeout(4)
            try:
                method, authority, _ = self.rfile.readline(1024).decode("ascii").split()
                for _ in range(40):
                    if self.rfile.readline(2048) in (b"\r\n", b""):
                        break
                else:
                    return
                if method != "CONNECT" or authority not in wanted:
                    return
                count("connect:name" if authority.startswith(NAME + ":") else "connect:literal")
                if refusal.exists():
                    count("connect:refused")
                    self.connection.sendall(b"HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
                    return
                with socket.create_connection((HOST, forwarded.server_port), timeout=3) as remote:
                    self.connection.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                    peers = {remote: self.connection, self.connection: remote}
                    while not refusal.exists():
                        ready, _, _ = select.select(list(peers), [], [], 2)
                        if not ready:
                            return
                        for peer in ready:
                            data = peer.recv(16384)
                            if not data:
                                return
                            peers[peer].sendall(data)
            except (OSError, UnicodeError, ValueError):
                return

    class Proxy(socketserver.ThreadingTCPServer):
        daemon_threads = True

    with direct, forwarded, Proxy((HOST, 0), Connect) as proxy, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.bind((HOST, 0))
        udp.settimeout(0.2)

        def watch_stun():
            while not stop.is_set():
                try:
                    data, _ = udp.recvfrom(2048)
                except TimeoutError:
                    continue
                if len(data) >= 20 and data[4:8] == b"\x21\x12\xa4\x42":
                    try:
                        phase = (root / "rtc-phase").read_text()
                    except FileNotFoundError:
                        continue
                    if phase in {"rtc-direct", "rtc-proxy"}:
                        count(phase)

        threads = [threading.Thread(target=server.serve_forever, daemon=True)
                   for server in (direct, forwarded, proxy)]
        def close_proxy_on_signal():
            while not stop.wait(0.05):
                if (root / "proxy-disconnect").is_file():
                    proxy.shutdown()
                    proxy.server_close()
                    (root / "proxy-listener-closed").touch()
                    return

        witness = threading.Thread(target=watch_stun, daemon=True)
        closer = threading.Thread(target=close_proxy_on_signal, daemon=True)
        binary = root / "probe"
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library",
                        str(ROOT / "Tests/Fixtures/lite-proxy/Probe.swift"), "-o", str(binary)],
                       check=True, timeout=30)
        for thread in [*threads, witness, closer]:
            thread.start()
        try:
            argv = [str(binary), str(root / "root.der"), str(proxy.server_address[1]),
                    str(direct.server_port), str(root), str(udp.getsockname()[1])]
            if parent_sandbox:
                rule = root / "parent-only.sb"
                rule.write_text('(version 1)\n(allow default)\n'
                                '(deny network-outbound (require-not '
                                f'(require-any (remote tcp "localhost:{proxy.server_address[1]}") '
                                '(control-name "com.apple.netsrc") (literal "/private/var/run/syslog"))))\n')
                argv = ["/usr/bin/sandbox-exec", "-f", str(rule), *argv, "--parent-sandbox"]
            result = subprocess.run(argv, check=False, capture_output=True, text=True, timeout=85)
            if result.returncode:
                raise RuntimeError(f"fixture process exited with status {result.returncode}; "
                                   f"sandbox setup denial: {'sandbox_apply' in result.stderr}")
        finally:
            stop.set()
            for server in (direct, forwarded, proxy):
                server.shutdown()
            for thread in [*threads, witness, closer]:
                thread.join(timeout=3)

    states = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
    control = all(states.get(phase) == "loaded" and counts[f"direct:{phase}"] == 1
                  for phase in ("direct-before", "direct-after"))
    named = states.get("named-proxy") == "loaded" and counts["forwarded:named-proxy"] == 1
    literal = states.get("literal-proxy") == "loaded" and counts["forwarded:literal-proxy"] == 1
    outage = states.get("literal-refused") == "failed" and counts["direct:literal-refused"] == 0
    disconnected = states.get("literal-disconnected") == "failed" and counts["direct:literal-disconnected"] == 0
    unintended_direct = any(counts[key] for key in ("direct:literal-proxy", "direct:literal-refused",
                                                     "direct:literal-disconnected", "rtc-proxy"))
    parent_boundary = (states.get("parent-proxy-socket") == "connected" and
                       states.get("parent-origin-socket") == "blocked")
    if parent_sandbox and not parent_boundary:
        status = "inconclusive"
    elif parent_sandbox and control:
        status = "failed"
    elif unintended_direct:
        status = "failed"
    elif control and named and literal and outage and disconnected:
        status = "partial"
    else:
        status = "inconclusive"
    return {"status": status,
            "scope": "system WebKit headless, loopback-only destinations, fresh nonpersistent stores",
            "boundary": "parent-process QA sandbox only" if parent_sandbox else "none",
            "parentSocketControl": parent_boundary if parent_sandbox else None,
            "httpsDirectControl": control, "httpsNamedViaConnect": named,
            "httpsLiteralViaConnect": literal, "httpsLiteralRefusal": outage,
            "httpsLiteralListenerClosed": disconnected,
            "dns": "unverified: CONNECT name arrival is not a DNS packet measurement",
            "webrtc": "direct UDP observed with proxy" if counts["rtc-proxy"] else
            "no proxy UDP observed in this case only" if counts["rtc-direct"] and states.get("rtc-proxy") == "gathered" else
            "unverified: no positive direct UDP control or no proxy page",
            "navigation": states, "counts": dict(sorted(counts.items()))}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--parent-sandbox", action="store_true", help="test only a disposable parent process")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="neantik-lite-route-audit-") as temp:
        report = run(Path(temp), parent_sandbox=args.parent_sandbox)
    print(json.dumps(report, indent=2, sort_keys=True))
    raise SystemExit(0 if report["status"] == "partial" else 1)
