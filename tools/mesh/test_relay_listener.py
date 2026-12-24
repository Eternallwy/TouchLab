"""Local fixtures only. No SSH, devices or Internet access."""
import asyncio
from contextlib import asynccontextmanager
import hmac
from pathlib import Path
import socket
import struct
import sys
import unittest
from unittest.mock import Mock, patch

import relay_listener as listener


HOST = ('127.0.0.1', 12001)
PAD = ('127.0.0.1', 12002)
KEY = {1: b'\x11' * 32, 2: b'\xfa' * 32}
KEYLINE = (' '.join(k.hex() for k in KEY.values()) + '\n').encode()
TOKEN_A = bytes(range(16))
TOKEN_B = bytes(reversed(TOKEN_A))


def pack(role, kind, seq, payload, key=None):
    body = struct.pack('!4sBBQ', b'TLU1', role, kind, seq) + payload
    return body + hmac.new(key or KEY[role], body, 'sha256').digest()[:16]


class Forwarding(unittest.TestCase):
    def setUp(self):
        self.relay = listener.Relay(KEY[1], KEY[2])

    def link(self):
        self.assertIsNone(self.relay.forward(pack(1, 3, 1, TOKEN_A), HOST, 0))
        self.assertEqual(self.relay.forward(pack(2, 3, 1, TOKEN_B), PAD, .1),
                         (HOST, pack(2, 3, 1, TOKEN_B, KEY[1])))
        self.assertEqual(self.relay.forward(pack(1, 4, 2, TOKEN_B), HOST, .2),
                         (PAD, pack(1, 4, 2, TOKEN_B, KEY[2])))
        self.assertEqual(self.relay.forward(pack(1, 3, 3, TOKEN_A), HOST, .3),
                         (PAD, pack(1, 3, 3, TOKEN_A, KEY[2])))
        self.assertEqual(self.relay.forward(pack(2, 4, 2, TOKEN_A), PAD, .4),
                         (HOST, pack(2, 4, 2, TOKEN_A, KEY[1])))

    def test_allowed_packets_are_opaque_and_retagged(self):
        self.link()
        for seq, (role, kind, size) in enumerate(((1, 1, 68), (2, 1, 68), (2, 1, 88),
                                                  (1, 2, 68), (1, 2, 69), (1, 2, 1188),
                                                  (2, 2, 68)), start=4):
            payload = b'\x80' * size
            sender, peer = (HOST, PAD) if role == 1 else (PAD, HOST)
            self.assertEqual(self.relay.forward(pack(role, kind, seq, payload), sender, 1),
                             (peer, pack(role, kind, seq, payload, KEY[3-role])))

    def test_malformed_no_state_changes(self):
        self.link()
        wrong = [(1, 1, 88), (1, 1, 67), (2, 1, 87), (1, 2, 67), (1, 2, 1189),
                 (2, 2, 69), (1, 3, 15), (1, 4, 17), (1, 5, 16), (0, 3, 16), (3, 3, 16)]
        for role, kind, size in wrong:
            packet = pack(role, kind, 4000, bytes(size), KEY.get(role, KEY[1]))
            self.assertIsNone(self.relay.forward(packet, PAD if role == 2 else HOST, 1))
        probe = pack(1, 3, 4000, TOKEN_A)
        for invalid in (probe[:-1], probe+b'x', b'NOPE'+probe[4:], probe[:-1]+bytes([probe[-1]^1]),
                        pack(1, 3, 0, TOKEN_A), pack(1, 3, 4000, TOKEN_A, KEY[2]),
                        pack(1, 4, 4000, TOKEN_B)):
            self.assertIsNone(self.relay.forward(invalid, HOST, 1))
        self.assertIsNone(self.relay.forward(probe, PAD, 1))
        self.assertIsNone(self.relay.forward(probe, ('127.0.0.1', 4443), 1))
        self.assertIsNotNone(self.relay.forward(pack(1, 1, 4, bytes(68)), HOST, 1))

    def test_replay_and_packet_reordering(self):
        self.link()
        for seq in (4000, 3999, 4000 - 255):
            packet = pack(1, 2, seq, bytes(120))
            self.assertIsNotNone(self.relay.forward(packet, HOST, 1))
            self.assertIsNone(self.relay.forward(packet, HOST, 1))
        self.assertIsNone(self.relay.forward(pack(1, 3, 4, TOKEN_B), HOST, 1))
        last = pack(1, 1, (1 << 64)-1, bytes(68))
        self.assertIsNotNone(self.relay.forward(last, HOST, 1))
        self.assertIsNone(self.relay.forward(last, HOST, 1))

    def test_inactive_and_unverified_rebinding(self):
        self.link()
        alt = ('127.0.0.1', 12345)
        self.assertIsNone(self.relay.forward(pack(2, 3, 3, TOKEN_A), alt, 4.399))
        self.assertIsNone(self.relay.forward(pack(2, 1, 3, bytes(68)), alt, 4.5))
        self.assertIsNone(self.relay.forward(pack(1, 3, 4, TOKEN_B), HOST, 4.6))
        self.assertIsNone(self.relay.forward(pack(2, 3, 2, TOKEN_A), alt, 4.7))
        self.assertIsNotNone(self.relay.forward(pack(2, 3, 3, TOKEN_A), alt, 4.8))
        self.assertIsNone(self.relay.forward(pack(1, 2, 5, bytes(1188)), HOST, 4.9))
        self.assertEqual(self.relay.forward(pack(1, 3, 6, TOKEN_B), HOST, 5)[0], alt)
        self.assertIsNone(self.relay.forward(pack(2, 4, 4, TOKEN_B), PAD, 5.1))
        self.assertIsNone(self.relay.forward(pack(2, 4, 4, TOKEN_A), alt, 5.1))
        self.assertIsNotNone(self.relay.forward(pack(2, 4, 4, TOKEN_B), alt, 5.2))
        self.assertEqual(self.relay.forward(pack(1, 2, 7, bytes(1188)), HOST, 5.3)[0], alt)

    def test_control_budget_isolated(self):
        self.link()
        data = bytes(1188)
        count = sum(self.relay.forward(pack(1, 2, i, data), HOST, 1) is not None
                    for i in range(4, 700))
        self.assertGreaterEqual(count, 100)
        self.assertLess(count, 696)
        self.assertIsNotNone(self.relay.forward(pack(1, 1, 701, bytes(68)), HOST, 1))
        self.assertIsNotNone(self.relay.forward(pack(1, 2, 702, data), HOST, 1.2))

    def test_pad_repairs_only_recent_verified_video_once(self):
        self.link()
        retries = []
        data = bytes(range(90))
        self.relay.forward(pack(1, 1, 4, bytes(68)), HOST, 1)
        video = self.relay.forward(pack(1, 2, 5, data), HOST, 1)
        self.relay.forward(pack(1, 2, 6, data), HOST, 1)
        request = pack(2, 5, 3, struct.pack('!QQ', 4, 3))
        for invalid in (pack(2, 5, 3, struct.pack('!QQ', 4, 511)),
                        pack(2, 5, 3, struct.pack('!QQ', 0, 32)),
                        pack(2, 5, 3, struct.pack('!QQ', (1<<64)-1, 3)),
                        pack(2, 5, 3, struct.pack('!QQ', 4, 3), KEY[1])):
            self.relay.forward(invalid, PAD, 1.01, retries)
        self.relay.forward(request, HOST, 1.02, retries)
        self.assertFalse(retries)
        self.assertIsNone(self.relay.forward(request, PAD, 1.05, retries))
        self.assertEqual(retries, [video])
        self.relay.forward(request, PAD, 1.06, retries)
        self.relay.forward(pack(2, 5, 4, struct.pack('!QQ', 5, 1)), PAD, 1.07, retries)
        self.relay.forward(pack(2, 5, 5, struct.pack('!QQ', 6, 1)), PAD, 1.11, retries)
        self.assertEqual(retries, [video])
        self.assertEqual((self.relay.asked, self.relay.hits), (4, 1))
        self.assertEqual(self.relay.cache.size, 0)

    def test_cache_budget_and_rebinding(self):
        self.link()
        for i in range(4, 440):
            self.relay.forward(pack(1, 2, i, bytes(1188)), HOST, 1)
        self.assertLessEqual(self.relay.cache.size, listener.CACHE_BYTES)
        self.assertLessEqual(len(self.relay.cache.items), listener.CACHE_PACKETS)
        self.assertNotIn(4, self.relay.cache.items)
        responses = []
        for n in range(3):
            self.relay.forward(pack(2, 5, n+3, struct.pack('!QQ', 100+8*n, 255)), PAD, 1.01, responses)
        self.assertEqual(len(responses), 16)
        self.relay.forward(pack(2, 3, 99, TOKEN_B), ('127.0.0.1', 9999), 6)
        self.assertEqual(self.relay.cache.size, 0)

    def test_feedback_beats_video_without_delaying_next_batch(self):
        self.link()
        sock, loop = Mock(), Mock()
        loop.time.return_value = 1
        sock.recvfrom.side_effect = [
            (pack(1, 2, 4, bytes(120)), HOST), (pack(1, 2, 5, bytes(90)), HOST),
            (pack(2, 2, 3, bytes(68)), PAD), (pack(2, 1, 4, bytes(88)), PAD), BlockingIOError()]
        sock.sendto.side_effect = lambda data, addr: len(data)
        listener.serve_datagrams(loop, sock, self.relay)
        self.assertEqual([call.args[0][4:6] for call in sock.sendto.call_args_list],
                         [bytes([2,2]), bytes([2,1]), bytes([1,2]), bytes([1,2])])
        self.assertEqual(self.relay.promoted, 2)
        sock.recvfrom.side_effect = [(pack(2, 5, 5, struct.pack('!QQ', 4, 1)), PAD), BlockingIOError()]
        listener.serve_datagrams(loop, sock, self.relay)
        self.assertEqual(sock.sendto.call_args_list[2], sock.sendto.call_args_list[-1])
        self.assertEqual(self.relay.repaired, 1)

    def test_flow_gaps_receives_and_send_failures(self):
        self.link()
        loop, sock = Mock(), Mock()
        probe = pack(1, 3, 4, TOKEN_A)
        sock.recvfrom.side_effect = [(probe, HOST), (probe, HOST), (b'bad', PAD),
                                     (pack(2, 4, 3, TOKEN_A), PAD),
                                     (pack(1, 2, 5, bytes(1188)), HOST),
                                     (pack(2, 1, 4, bytes(88)), PAD), BlockingIOError()]
        loop.time.side_effect = [1.1, 1.2, 1.3, 1.45, 1.6, 1.65, 1.651]
        sock.sendto.side_effect = [46, 46, 118, BlockingIOError()]
        with patch.object(listener.os, 'write') as write:
            self.relay.report(1)  # Discard the tick containing the final handshake.
            write.reset_mock()
            listener.serve_datagrams(loop, sock, self.relay)
            self.relay.report(1)
            write.assert_called_once_with(1, b'UDP_FLOW 500 1050 2 2 46 164 1\n'
                                         b'UDP_EDGE 0 0 0 0 0 0 0 0 0 0 1 551000\n')
            self.relay.report(1)
            write.assert_called_once()
            self.relay.forward(pack(1, 3, 6, TOKEN_B), HOST, 3.85)
            self.relay.report(1)
            write.assert_called_with(1, b'UDP_FLOW 2250 0 1 0 0 0 0\n')

    def test_blocked_report_drops_tick_without_backlog(self):
        self.link()
        with patch.object(listener.os, 'write', side_effect=BlockingIOError()) as write:
            self.relay.report(1)
            self.relay.report(1)
            write.assert_called_once()
            self.assertIsNotNone(self.relay.forward(pack(2, 1, 3, bytes(68)), PAD, 1.5))
            self.relay.report(1)
            write.assert_called_with(1, b'UDP_FLOW 0 1100 0 1 0 0 0\n')


@asynccontextmanager
async def running(udp=True, lifetime=8):
    async def echo(reader, writer):
        try:
            writer.write(await reader.readexactly(5))
            await writer.drain()
        finally:
            writer.close()

    loopback = '127.0.0.1'
    for _ in range(32):
        server = await asyncio.start_server(echo, loopback, 0)
        local = server.sockets[0].getsockname()[1]
        if local >= 49152:
            break
        server.close()
        await server.wait_closed()
    else:
        raise RuntimeError('no local high port for test')
    async with server:
        with socket.socket() as sock, socket.socket(type=socket.SOCK_DGRAM) as datagram:
            sock.bind((loopback, 0))
            port = sock.getsockname()[1]
            datagram.bind((loopback, port))
        mode = 'udp' if udp else None
        script = ("import asyncio, relay_listener as relay; "
                  f"asyncio.run(relay.serve({port},{local},{lifetime},{mode!r},bind_host='127.0.0.1'))")
        proc = await asyncio.create_subprocess_exec(
            sys.executable, '-u', '-B', '-c', script, cwd=Path(__file__).parent,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        try:
            if await asyncio.wait_for(proc.stdout.readline(), 4) != b'TLS_LISTENER_READY\n':
                raise RuntimeError('local fixture startup failed')
            yield proc, (loopback, port)
        finally:
            proc.stdin.close()
            try:
                await asyncio.wait_for(proc.wait(), 3)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()
                raise
            if proc.returncode or await proc.stderr.read() or await proc.stdout.read():
                raise RuntimeError('unexpected output or fixture exit')


class Listener(unittest.IsolatedAsyncioTestCase):
    async def test_tcp_early_and_udp_after_key(self):
        async with running() as (proc, address):
            proc.stdin.write(KEYLINE[:30])
            reader, writer = await asyncio.open_connection(*address)
            writer.write(b'\x16\x03abc')
            self.assertEqual(await asyncio.wait_for(reader.readexactly(5), 2), b'\x16\x03abc')
            writer.close()
            await writer.wait_closed()
            loop = asyncio.get_running_loop()
            with socket.socket(type=socket.SOCK_DGRAM) as mac, socket.socket(type=socket.SOCK_DGRAM) as pad:
                for s in (mac, pad):
                    s.setblocking(False)
                    s.connect(address)
                mac.send(pack(1, 3, 1, TOKEN_A))
                pad.send(pack(2, 3, 1, TOKEN_B))
                with self.assertRaises(asyncio.TimeoutError):
                    await asyncio.wait_for(loop.sock_recv(mac, 1500), .05)
                proc.stdin.write(KEYLINE[30:])
                self.assertEqual(await asyncio.wait_for(proc.stdout.readline(), 2), b'UDP_LISTENER_READY\n')
                mac.send(pack(1, 3, 1, TOKEN_A))
                pad.send(pack(2, 3, 1, TOKEN_B))
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(mac, 1500), 2),
                                 pack(2, 3, 1, TOKEN_B, KEY[1]))
                mac.send(pack(1, 4, 2, TOKEN_B))
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(pad, 1500), 2),
                                 pack(1, 4, 2, TOKEN_B, KEY[2]))
                pad.send(pack(2, 1, 2, bytes(68)))
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(mac, 1500), 2),
                                 pack(2, 1, 2, bytes(68), KEY[1]))
                # Only Mac has echoed a challenge so far, nothing to publish.
                with self.assertRaises(asyncio.TimeoutError):
                    await asyncio.wait_for(proc.stdout.readline(), 1.1)
                mac.send(pack(1, 3, 3, TOKEN_A))
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(pad, 1500), 2),
                                 pack(1, 3, 3, TOKEN_A, KEY[2]))
                pad.send(pack(2, 4, 3, TOKEN_A))
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(mac, 1500), 2),
                                 pack(2, 4, 3, TOKEN_A, KEY[1]))
                mac.send(pack(1, 2, 4, bytes(1188)))
                self.assertEqual(await asyncio.wait_for(loop.sock_recv(pad, 1500), 2),
                                 pack(1, 2, 4, bytes(1188), KEY[2]))
                self.assertEqual(await asyncio.wait_for(proc.stdout.readline(), 2),
                                 b'UDP_FLOW 0 0 1 1 1218 46 0\n')
                self.assertRegex(await asyncio.wait_for(proc.stdout.readline(), 2),
                                 rb'^UDP_EDGE(?: [0-9]+){12}\n$')
            proc.stdin.write(b'!')
            await asyncio.wait_for(proc.wait(), 2)
        with socket.socket(type=socket.SOCK_DGRAM) as sock:
            sock.bind(address)

    async def test_reject_malformed_control(self):
        for data in (b'\n', KEYLINE.upper(), KEYLINE + b'x', b'11'*32+b' '+b'11'*32+b'\n'):
            async with running() as (proc, _):
                proc.stdin.write(data)
                await asyncio.wait_for(proc.wait(), 2)

    async def test_tcp_only_and_termination(self):
        async with running(udp=False) as (proc, address):
            with socket.socket(type=socket.SOCK_DGRAM) as s:
                s.bind(address)
            proc.stdin.close()
            await asyncio.wait_for(proc.wait(), 2)
        async with running(lifetime=.05) as (proc, _):
            await asyncio.wait_for(proc.wait(), 2)


if __name__ == '__main__':
    unittest.main()
