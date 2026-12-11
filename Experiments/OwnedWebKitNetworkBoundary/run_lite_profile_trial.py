#!/usr/bin/env python3
"""Run the local, signed Lite fixture using a fresh private directory per trial."""
import argparse
import hashlib
import importlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from contextlib import ExitStack

from dns_tls_fixture import DNS, reply_matches
from lite_outage_witness import OutageOrigin, acknowledged_during_outage, wall_ms
from stun_fixture import OwnedSTUN
import tls_fixture as tls

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / 'scripts'))
pack = importlib.import_module('package-webkit-host')
verify = importlib.import_module('verify-webkit-host-pin')
NAME = 'lite-route.neantik-dns.invalid'
TEAM = 'H6VGU2M6JD'
SIGNER = '474F7C78F33EE324C24F6F5AE0443EB713E85E60'
ARCHIVE_PIN = '3141195b254c075cb074748065b3742097a8dc55c869ba0e3c717e848c8cd52c'


def run(*argv):
    return subprocess.run(argv, check=True, capture_output=True, timeout=300)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def make_app(work, dev, archive, origin, tunnel, cert):
    if digest(archive) != ARCHIVE_PIN:
        raise ValueError('unexpected source archive')
    source = work / 'source'
    run('ditto', '-x', '-k', archive, source)
    upstream = source / 'NeAntik.app'
    run('codesign', '--verify', '--deep', '--strict', upstream)
    verify.verify(upstream, require_network_sandbox_pin=True)
    info = pack.read_info(dev, allow_development_qa=True)
    if (info['CFBundleIdentifier'] != pack.DEVELOPMENT_BUNDLE_ID
            or info.get('NeAntikEngineScope') != 'external-browsers-system-webkit-dev'
            or (dev / pack.HOST_BUNDLE_RELATIVE_PATH).exists()):
        raise ValueError('expected a fresh Dev Lite manager')
    app = work / 'NeAntik Lite Profile QA.app'
    run('ditto', dev, app)
    info['NeAntikDevelopmentFixtureRoot'] = tempfile.mkdtemp(prefix='neantik-dev-fixture.', dir='/private/tmp')
    host = app / pack.HOST_BUNDLE_RELATIVE_PATH
    host.parent.mkdir(parents=True)
    run('ditto', upstream / pack.HOST_BUNDLE_RELATIVE_PATH, host)
    for name in ('NeAntikRuntimeCompliance', 'NeAntikRuntimeEvidence', 'NeAntikRuntimeLicenses', 'NeAntikRuntimeNotices.md'):
        run('ditto', upstream / 'Contents/Resources' / name, app / 'Contents/Resources' / name)
    host_info_path = host / 'Contents/Info.plist'
    host_info = plistlib.loads(host_info_path.read_bytes())
    for key in (pack.PRODUCTION_PRESENTER_KEY, pack.PRODUCTION_RTC_RELAY_KEY):
        host_info.pop(key, None)
    host_id = pack.DEVELOPMENT_BUNDLE_ID + '.webkit-host'
    host_info.update(CFBundleIdentifier=host_id, NeAntikLiteDetachedRouteFixture=True)
    url = f'https://{NAME}:{origin.port}'
    host_info.update(pack.host_qa_tls_scope(pack.DEVELOPMENT_BUNDLE_ID, True, (cert / 'ca.der').read_bytes(), [url]))
    host_info.update(pack.host_ats_policy(pack.DEVELOPMENT_BUNDLE_ID, True, [url]))
    host_info_path.write_bytes(plistlib.dumps(host_info))
    executable = host / 'Contents/MacOS/NeAntikWebKitHost'
    staged_host = REPO / '.build/neantik-local/webkit-standalone-host/out/Products/Release/NeAntikWebKitHost-owned'
    pack.verify_runtime_webkit_linkage(staged_host)
    shutil.copyfile(staged_host, executable)
    run('codesign', '--force', '--options', 'runtime', '--timestamp=none', '--sign', SIGNER, host)
    cdhash = pack.parse_cdhash(run('codesign', '-dv', '--verbose=4', executable).stderr.decode())
    info = pack.pinned_info(info, digest(executable), cdhash, host_id)
    info[pack.NETWORK_PROCESS_PIN_KEY] = pack.network_process_pin(host / 'Contents/Frameworks')
    info.update(NeAntikDeveloperTeamIdentifier=TEAM, NeAntikLiteRouteFixture={'proxyPort': tunnel.port, 'httpsPort': origin.port})
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    run('codesign', '--force', '--options', 'runtime', '--timestamp=none', '--sign', SIGNER, app)
    run('codesign', '--verify', '--deep', '--strict', app)
    pins = verify.verify(app, require_network_sandbox_pin=True)
    return app, pins


def observe_mdns(stack, labels):
    counts = dict.fromkeys(labels, 0)
    sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
    for option in (socket.SO_REUSEPORT, socket.SO_REUSEADDR):
        sock.setsockopt(socket.SOL_SOCKET, option, 1)
    sock.bind(('', 5353))
    sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                    socket.inet_aton('224.0.0.251') + socket.inet_aton('0.0.0.0'))
    sock.settimeout(.2)
    stop = threading.Event()

    def collect():
        while not stop.is_set():
            try:
                packet, _ = sock.recvfrom(4096)
            except TimeoutError:
                continue
            if len(packet) >= 12 and not packet[2] & 128:
                for label in labels:
                    if bytes([len(label)]) + label.encode() + b'\x05local\x00' in packet.lower():
                        counts[label] += 1
    watcher = threading.Thread(target=collect, daemon=True)
    watcher.start()
    stack.callback(watcher.join)
    stack.callback(stop.set)
    return counts


def make_resolver(stack, port=0, names=(NAME,), *, exercise_tcp=False):
    udp_counts = dict.fromkeys(names, 0)
    tcp_counts = dict.fromkeys(names, 0)

    def reply(packet, counts, truncate=False):
        try:
            query = DNS.question(packet)
        except DNS.DNSMessageError:
            return b''
        known = query['name'] in counts
        if known:
            counts[query['name']] += 1
        if truncate and known:
            flags = 0x8600 | (query['flags'] & 0x0100)
            return struct.pack('!6H', query['identifier'], flags, 1, 0, 0, 0) + query['question']
        return DNS.reply(packet, known=known)

    class UDP(socketserver.BaseRequestHandler):
        def handle(self):
            packet, sock = self.request
            answer = reply(packet, udp_counts, exercise_tcp)
            if answer:
                sock.sendto(answer, self.client_address)

    class TCP(socketserver.StreamRequestHandler):
        def handle(self):
            self.connection.settimeout(2)
            try:
                length = self.rfile.read(2)
                if len(length) != 2:
                    return
                size = int.from_bytes(length, 'big')
                if not 17 <= size <= DNS.MAX_PACKET:
                    return
                answer = reply(self.rfile.read(size), tcp_counts)
                if answer:
                    self.wfile.write(len(answer).to_bytes(2, 'big') + answer)
            except OSError:
                return

    def serve(server):
        stack.enter_context(server)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        stack.callback(thread.join)
        stack.callback(server.shutdown)

    udp = socketserver.UDPServer(('127.0.0.1', port), UDP)
    serve(udp)
    udp.counts = udp_counts
    udp.tcp_counts = tcp_counts
    if exercise_tcp:
        serve(socketserver.ThreadingTCPServer(udp.server_address, TCP))
    return udp


def make_certificate(work):
    cert = tls.certificates(work / 'cert', '127.0.0.1')
    ext = cert / 'leaf.ext'
    ext.write_text(ext.read_text().replace('DNS:owned-tls.invalid', 'DNS:' + NAME))
    run('/usr/bin/openssl', 'x509', '-req', '-in', cert / 'leaf.csr', '-CA', cert / 'ca.pem',
        '-CAkey', cert / 'ca.key', '-set_serial', '2', '-days', '1', '-sha256', '-extfile', ext, '-out', cert / 'leaf.pem')
    return cert


def trial(work, dev, archive, wrong_password, stack, unicast_port=None, prepared=None, dns_only=False, check_post=False):
    if dns_only and (unicast_port is None or wrong_password):
        raise ValueError('DNS-only scope requires a working upstream and a scoped unicast resolver')
    if prepared:
        app, cert, direct = prepared
        run('codesign', '--verify', '--deep', '--strict', app)
        pins = verify.verify(app, require_network_sandbox_pin=True)
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        if info['CFBundleIdentifier'] != pack.DEVELOPMENT_BUNDLE_ID:
            raise ValueError('prepared route trial requires a signed Dev fixture')
        ports = info['NeAntikLiteRouteFixture']
        if any(type(ports.get(k)) is not int or not 1024 <= ports[k] <= 65535 for k in ('httpsPort', 'proxyPort')):
            raise ValueError('invalid fixture ports')
        root = Path(info['NeAntikDevelopmentFixtureRoot'])
        if not re.fullmatch(r'/private/tmp/neantik-dev-fixture\.[A-Za-z0-9]+', str(root)):
            raise ValueError('invalid fixture root')
    else:
        cert = make_certificate(work)
        ports = {'httpsPort': 0, 'proxyPort': 0}
    origin = OutageOrigin('127.0.0.1', '', cert, persistence_nonce=uuid.uuid4().hex, attribute_routes=True,
                         port=ports['httpsPort'])
    stack.callback(origin.stop)
    stun = OwnedSTUN(os.environ.get('NEANTIK_QA_STUN_BIND', '127.0.0.1'))
    stack.callback(stun.stop)
    stun.verify_canary()
    control_name, proxied_name = (str(uuid.uuid4()) for _ in range(2))
    mdns = observe_mdns(stack, [control_name, proxied_name])
    control_fqdn = control_name + '.neantik-qa.test'
    protected_fqdn = proxied_name + '.neantik-qa.test'
    ordinary = None
    if unicast_port is not None:
        if not 1024 <= unicast_port <= 65535:
            raise ValueError('unicast fixture needs an unprivileged port')
        ordinary = make_resolver(stack, unicast_port, (control_fqdn, protected_fqdn), exercise_tcp=True)
    origin.arm(stun.port, proxied_name, unicast=ordinary is not None, stun_address=stun.address, check_post=check_post)
    authority = f'{NAME}:{origin.port}'
    resolver = make_resolver(stack)

    def validate(target, destination):
        if target != authority or destination != ('127.0.0.1', origin.port):
            return False
        ident = int.from_bytes(os.urandom(2), 'big')
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(1)
            sock.sendto(DNS.query(NAME, ident), resolver.server_address)
            answer, sender = sock.recvfrom(2048)
        return reply_matches(answer, sender, server=resolver.server_address, identifier=ident, name=NAME, address='127.0.0.1')

    password = str(uuid.uuid4())
    def listen(route, port=0):
        tunnel = tls.Tunnel({authority: origin}, tls.authorization('qa', password),
                            port=port, dns_validator=validate, route=route)
        stack.callback(tunnel.stop)
        return tunnel
    proxy = listen('A', ports['proxyPort'])
    if not prepared:
        app, pins = make_app(work, dev, archive, origin, proxy, cert)
        direct = work / 'DNSControl'
        run('xcrun', 'swiftc', '-parse-as-library', '-module-cache-path', work / 'modules',
            Path(__file__).with_name('LiteDirectControl.swift'), '-o', direct)
    manager = app / 'Contents/MacOS/NeAntik'
    run(sys.executable, '-B', REPO / 'scripts/native-qa-readiness.py', '--check')
    run(direct, str(origin.port), str(stun.port), control_name, *(['--unicast'] if ordinary else []))
    baseline = dict(https=origin.snapshot()['unattributedConnections'], stun=stun.snapshot()['browserRequests'], mdns=mdns[control_name])
    if ordinary:
        baseline['unicastUDP'] = ordinary.counts[control_fqdn]
        baseline['unicastTCP'] = ordinary.tcp_counts[control_fqdn]
    required_controls = ('https', 'unicastUDP', 'unicastTCP') if dns_only else baseline.keys()
    if any(baseline[k] < 1 for k in required_controls):
        raise ValueError(f'missing browser positive control: {baseline}')
    if prepared:
        root.mkdir(mode=0o700)
    closed = reopening = recovery = None
    with (work / 'manager.stderr').open('xb') as log:
        process = subprocess.Popen([manager, '--lite-profile-route-qa'], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=log)
        try:
            process.stdin.write(((str(uuid.uuid4()) if wrong_password else password) + '\n').encode())
            process.stdin.close()
            deadline = time.monotonic() + 90
            while process.poll() is None:
                if time.monotonic() >= deadline:
                    raise TimeoutError('fixture manager timeout')
                if closed is None and origin.snapshot()['pageResponses']:
                    if not proxy.stop():
                        raise ValueError('proxy failed to drain')
                    closed = wall_ms()
                if closed and reopening is None and wall_ms() > closed + 6500:
                    reopening = wall_ms()
                    recovery = listen('B', proxy.port)
                time.sleep(.1)
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=15)
    direct_counts = dict(https=origin.snapshot()['unattributedConnections']-baseline['https'],
                         stun=stun.snapshot()['browserRequests']-baseline['stun'], mdns=mdns[proxied_name])
    if ordinary:
        direct_counts['unicastUDP'] = ordinary.counts[protected_fqdn]
        direct_counts['unicastTCP'] = ordinary.tcp_counts[protected_fqdn]
    auth = proxy.snapshot()
    passed = process.returncode == 0 and all(n == 0 for n in direct_counts.values())
    if wrong_password:
        passed = passed and auth.get('authRejected', 0) > 0 and auth['authenticated'] == resolver.counts[NAME] == origin.snapshot()['pageResponses'] == 0
    else:
        passed = (passed and acknowledged_during_outage(origin.received_ack, closed, reopening)
                  and origin.rtc_outcome == 'unavailable' and auth['authenticated'] > 0
                  and recovery is not None and recovery.snapshot()['authenticated'] > 0 and resolver.counts[NAME] >= 2)
    if check_post:
        passed = passed and origin.post_steps == ["post-start", "post-finish"]
    return dict(passed=passed, postRedirectSteps=origin.post_steps, releaseQualified=False, scope="unicastDNS" if dns_only else "network", control=baseline, directCounts=direct_counts,
                managerExit=process.returncode, signedManagerSHA256=digest(manager), pins=pins, wrongPassword=wrong_password,
                authorized=auth['authenticated'], rejected407=auth.get('authRejected', 0), brokerDNS=resolver.counts[NAME],
                recoveryAuthorized=recovery.snapshot()['authenticated'] if recovery else 0,
                listenerClosedMs=closed, listenerReopeningMs=reopening, browserStamps=origin.received_ack,
                rtcOutcome=origin.rtc_outcome, unicastDNS=('scoped UDP/TCP resolver observed' if ordinary and passed and not wrong_password else 'unverified'))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--dev-app', type=Path)
    mode.add_argument('--prepared-app', type=Path, help='Already signed Dev bundle bound to the guest fixture')
    parser.add_argument('--runtime-archive', type=Path)
    parser.add_argument('--guest-cert-dir', type=Path)
    parser.add_argument('--guest-control', type=Path)
    parser.add_argument('--dns-only', action='store_true',
                        help='Require HTTPS and unicast positive controls. This scope cannot qualify WebRTC.')
    parser.add_argument('--wrong-password', action='store_true')
    parser.add_argument('--check-post-redirect', action='store_true', help='Verify POST body and header across an HTTP 307 after recovery')
    parser.add_argument('--unicast-dns-port', type=int,
                        help='Port of the loopback resolver configured for neantik-qa.test in the QA guest')
    args = parser.parse_args()
    if args.prepared_app:
        if not (args.guest_cert_dir and args.guest_control) or args.runtime_archive:
            parser.error('--prepared-app requires --guest-cert-dir and --guest-control')
        prepared = (args.prepared_app, args.guest_cert_dir, args.guest_control)
    else:
        if not args.runtime_archive or args.guest_cert_dir or args.guest_control:
            parser.error('--dev-app requires --runtime-archive and builds its own controls')
        prepared = None
    work = Path(tempfile.mkdtemp(prefix='neantik-lite-trial.', dir='/private/tmp'))
    print(f'Local QA directory: {work}', flush=True)
    with ExitStack() as stack:
        result = trial(work, args.dev_app, args.runtime_archive, args.wrong_password, stack,
                       args.unicast_dns_port, prepared, args.dns_only, args.check_post_redirect)
    (work / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))
    sys.exit(0 if result['passed'] else 1)
