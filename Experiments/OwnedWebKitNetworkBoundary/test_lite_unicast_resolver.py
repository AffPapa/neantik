import socket
import struct
import unittest
from contextlib import ExitStack

from dns_tls_fixture import DNS
from run_lite_profile_trial import make_resolver


class LiteUnicastResolverTests(unittest.TestCase):
    def test_truncated_udp_then_tcp_counts_only_the_requested_name(self):
        names = ('direct.neantik-qa.test', 'profile.neantik-qa.test')
        with ExitStack() as stack:
            server = make_resolver(stack, names=names, exercise_tcp=True)
            packet = DNS.query(names[0], 123)
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
                udp.settimeout(2)
                udp.sendto(packet, server.server_address)
                response, _ = udp.recvfrom(DNS.MAX_PACKET)
                identifier, flags, questions, answers, _, _ = struct.unpack('!6H', response[:12])
                self.assertEqual((identifier, questions, answers), (123, 1, 0))
                self.assertTrue(flags & 0x0200)
            with socket.create_connection(server.server_address, timeout=2) as tcp, tcp.makefile('rb') as stream:
                tcp.sendall(len(packet).to_bytes(2, 'big') + packet)
                size = int.from_bytes(stream.read(2), 'big')
                answer = DNS.question(stream.read(size), response=True)
                self.assertEqual((answer['name'], answer['answers']), (names[0], 1))
            self.assertEqual(server.counts, {names[0]: 1, names[1]: 0})
            self.assertEqual(server.tcp_counts, {names[0]: 1, names[1]: 0})
