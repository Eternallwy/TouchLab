"""Random probe tests with in-memory channels and a simulated clock. No adb or network."""
import base64
from contextlib import redirect_stdout
from io import BytesIO, StringIO
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import pad_network as probe


class Pipe:
    def __init__(self):
        self.queue = bytearray()

    def read(self, size):
        # Model an adb byte stream, including reads shorter than one datagram.
        count = min(size, 49)
        chunk = self.queue[:count]
        del self.queue[:count]
        return bytes(chunk)


class Lane:
    def __init__(self, port):
        self.source = ('127.0.0.1', port)
        self.queue = []
        self.stdin, self.stdout = self, Pipe()
        self.requests, self.responses = [], []
        self.drop_requests, self.drop_responses = set(), set()
        self.duplicate = False

    def setblocking(self, value):
        assert not value

    def write(self, marker):
        self.requests.append(marker)
        if len(self.requests) not in self.drop_requests:
            self.queue.append((marker, self.source))
            if self.duplicate:
                self.queue.append((marker, self.source))
        return len(marker)

    def recvfrom(self, size):
        return self.queue.pop(0)

    def sendto(self, response, source):
        assert source == self.source
        self.responses.append(response)
        if len(self.responses) not in self.drop_responses:
            self.stdout.queue.extend(response)
            if self.duplicate:
                self.stdout.queue.extend(response)
        return len(response)


class PadNetwork(unittest.TestCase):
    def setUp(self):
        self.control, self.video = Lane(31001), Lane(31002)
        self.now = 0
        self.log = StringIO()

    def advance(self, seconds):
        self.now += seconds

    def select(self, inputs, write, error, timeout):
        active = [item for item in inputs if item.queue]
        if not active:
            self.advance(timeout)
        return active, [], []

    def sample(self):
        lanes = [self.control, self.video]
        with patch.object(probe.time, 'monotonic', lambda: self.now), \
                patch.object(probe.time, 'sleep', self.advance), \
                patch.object(probe.select, 'select', self.select), \
                redirect_stdout(self.log):
            probe.sample(lanes, lanes)

    def test_clean(self):
        self.sample()
        self.assertIn('RETRIES control=0 video=0', self.log.getvalue())
        self.assertAlmostEqual(self.now, 18)
        for lane, size in ((self.control, 68), (self.video, 1188)):
            self.assertEqual(len(lane.requests), 30)
            self.assertEqual(len(set(lane.requests)), 30)
            self.assertEqual(len(lane.responses), 30)
            for request, response in zip(lane.requests, lane.responses):
                self.assertEqual(len(request), 68)
                self.assertEqual(len(response), size)
                self.assertEqual(response[:68], request)
        self.assertFalse(set(self.control.requests).intersection(self.video.requests))
        self.assertNotEqual(self.video.responses[0][68:], bytes(1120))

    def test_ordered_both_directions_with_interleaved_stats(self):
        mac, pad = SimpleNamespace(stdout=Pipe()), SimpleNamespace(stdout=Pipe())
        sent = []

        def send(sender, line):
            marker = base64.b64decode(line.removeprefix('SESSION '), validate=True)
            sent.append((sender, len(marker)))
            target = mac if sender is pad else pad
            target.stdout.queue.extend(b'STATS 1 2 0\nUDPSTATS 1 1 1\n')
            target.stdout.queue.extend((line+'\n').encode())

        with patch.object(probe, 'write_line', send), \
                patch.object(probe.select, 'select', self.select), redirect_stdout(self.log):
            probe.check_session(mac, pad)
        self.assertEqual(sent, [(pad, 64), (mac, 96)])
        self.assertEqual(self.log.getvalue(), 'ORDERED pad_to_mac=1 mac_to_pad=1\n')

    def test_ordered_rejects_partial_or_unexpected_without_logging(self):
        for value in (b'SESSION private', b'SESSION private\n', b'x'*257, b'ERROR private\n'):
            with self.subTest(size=len(value)):
                node = SimpleNamespace(stdout=Pipe())
                node.stdout.queue.extend(value)
                with patch.object(probe.select, 'select', self.select), \
                        self.assertRaises(SystemExit) as caught:
                    probe.expect_session(node, b'SESSION expected\n', probe.time.monotonic()+5)
                self.assertNotIn('private', str(caught.exception))

    def test_probe_gaps(self):
        for suffix in (b'', b' 623 93 4 0 551 745'):
            output = StringIO()
            with redirect_stdout(output):
                data = b'STATS 0 12 0\nUDPSTATS 11 1 1'+suffix+b'\n'
                self.assertEqual(probe.stats('PAD', SimpleNamespace(stdout=BytesIO(data))),
                                 'PAD_MESH direct=0 relay=12 other=0')
            self.assertIn('PAD_UDP udp=11 tcp=1 fast=1',output.getvalue())
            self.assertEqual('sendMaxMs=93 writeMaxMs=4 errors=0 echoes=551 echoMaxMs=745' in output.getvalue(),
                             bool(suffix))

    def test_independent_losses_and_old_duplicates(self):
        self.video.drop_requests = {1, 2}
        self.control.drop_responses = {8}
        self.video.duplicate = True
        self.sample()
        self.assertEqual(len(set(self.video.requests)), 30)
        self.assertEqual(len(set(self.control.requests)), 30)
        self.assertEqual(len(self.control.requests), 31)
        self.assertEqual(len(self.video.requests), 32)
        self.assertIn('ECHO 30 ', self.log.getvalue())
        self.assertIn('RETRIES control=1 video=2', self.log.getvalue())

    def test_only_stale_responses_never_pass(self):
        self.video.duplicate = True
        self.video.drop_requests = {2, 3, 4}
        with self.assertRaisesRegex(SystemExit, 'timeout'):
            self.sample()
        self.assertAlmostEqual(self.now, 4.6)
        self.assertEqual(len(self.control.requests), 2)
        self.assertEqual(len(self.video.requests), 4)
        self.assertIn('RETRIES control=0 video=2', self.log.getvalue())

    def test_absolute_budget(self):
        self.video.drop_requests = {i for i in range(1, 91) if i % 3}
        with self.assertRaisesRegex(SystemExit, 'timeout'):
            self.sample()
        self.assertEqual(self.now, 33)
        self.assertNotIn('ECHO 30 ', self.log.getvalue())

    def test_corrupt_and_wrong_lane(self):
        for corrupt in ('wrong lane', 'wrong address', 'changed port', 'bad padding', 'old altered'):
            with self.subTest(corrupt=corrupt):
                lane = Lane(31002)
                p = probe.Probe(lane, lane, 1120)
                p.begin(0)
                p.echo()
                while not p.done:
                    p.receive()
                previous = p.response
                p.begin(1)
                if corrupt in ('wrong lane', 'wrong address', 'changed port'):
                    lane.queue[0] = {
                        'wrong lane': (previous[:68][::-1], lane.source),
                        'wrong address': (p.marker, ('127.0.0.2', 31002)),
                        'changed port': (p.marker, ('127.0.0.1', 31001)),
                    }[corrupt]
                    with self.assertRaisesRegex(SystemExit, 'unexpected local'):
                        p.echo()
                else:
                    p.echo()
                    payload = previous if corrupt == 'old altered' else p.response
                    lane.stdout.queue[:] = payload[:-1] + bytes([payload[-1] ^ 1])
                    with self.assertRaisesRegex(SystemExit, 'response mismatch'):
                        while not p.done:
                            p.receive()

    def test_early_echo_cannot_replace_request(self):
        lane = self.control
        p = probe.Probe(lane, lane, 0)
        p.begin(0)
        lane.stdout.queue.extend(p.marker)
        with self.assertRaisesRegex(SystemExit, 'response mismatch'):
            while not p.done:
                p.receive()


if __name__ == '__main__':
    unittest.main()
