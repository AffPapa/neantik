"""Owned-page acknowledgments for a Lite browser outage and recovery trial."""
import ipaddress
import re
import time
import uuid

import probe
from tls_fixture import TLSOrigin


class OutageOrigin(TLSOrigin):
    def arm(self, udp_port, dns_label, *, unicast=False, stun_address="127.0.0.1"):
        label = str(uuid.UUID(dns_label))
        self.received_ack = None
        self.rtc_outcome = None
        unicast_fetch = ""
        if unicast:
            unicast_fetch = ('fetch("https://DNS_LABEL.neantik-qa.test:ORIGIN_PORT/", '
                             '{mode:"no-cors", cache:"no-store"}).catch(()=>{});')
        self.marker = """
<script>
async function tryRoutes() {
    const stamps = [];
    fetch("https://127.0.0.1:ORIGIN_PORT/outage", {mode:"no-cors", cache:"no-store"}).catch(()=>{});
    stamps.push(Date.now());
    let outcome = "unavailable";
    let peer;
    try {
        if (typeof RTCPeerConnection === "function") {
            peer = new RTCPeerConnection({iceServers:[{urls:"stun:STUN_ADDRESS:STUN_PORT"}]});
            peer.createDataChannel("owned");
            await peer.setLocalDescription(await peer.createOffer());
            outcome = "offered";
        }
    } catch { outcome = "rejected"; }
    finally { if (peer) setTimeout(()=>peer.close(), 1500); }
    stamps.push(Date.now());
    fetch("https://DNS_LABEL.local:ORIGIN_PORT/", {mode:"no-cors", cache:"no-store"}).catch(()=>{});
    UNICAST_FETCH
    stamps.push(Date.now());
    const timer = setInterval(async () => {
        try {
            const response = await fetch("/ack/NONCE/"+outcome+"/"+stamps.join("/"), {cache:"no-store"});
            if (response.ok) clearInterval(timer);
        } catch {}
    }, 600);
}
setTimeout(tryRoutes, 2500);
</script>"""
        for token, value in (("UNICAST_FETCH", unicast_fetch), ("ORIGIN_PORT", str(self.port)),
                             ("STUN_ADDRESS", str(ipaddress.IPv4Address(stun_address))), ("STUN_PORT", str(udp_port)), ("DNS_LABEL", label), ("NONCE", self.persistence_nonce)):
            self.marker = self.marker.replace(token, value)

    def serve_persistence(self, client, route):
        client.settimeout(5)
        line = probe.read_header(client).split(b'\r\n', 1)[0]
        if line == b'GET / HTTP/1.1':
            body = self.marker.encode('ascii')
            client.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\n'
                           + f'Content-Length: {len(body)}\r\nConnection: close\r\n\r\n'.encode() + body)
            self.record_persistence_request('page', 'responded', route=route)
            self.increment('pageResponses')
            return
        pattern = rf'GET /ack/{self.persistence_nonce}/(unavailable|offered|rejected)/(\d{{13}})/(\d{{13}})/(\d{{13}}) HTTP/1\.1'
        match = re.fullmatch(pattern.encode(), line)
        if match and route == 'B':
            with self.lock:
                if self.received_ack is None:
                    self.rtc_outcome = match.group(1).decode("ascii")
                    self.received_ack = tuple(int(stamp) for stamp in match.groups()[1:])
            client.sendall(b'HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n')
        else:
            client.sendall(b'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')


def wall_ms():
    return time.time_ns() // 1_000_000


def acknowledged_during_outage(stamps, closed_ms, reopening_ms):
    return (isinstance(stamps, (tuple, list)) and len(stamps) == 3
            and type(closed_ms) is int and type(reopening_ms) is int
            and all(type(stamp) is int for stamp in stamps)
            and closed_ms < stamps[0] <= stamps[1] <= stamps[2] < reopening_ms)
