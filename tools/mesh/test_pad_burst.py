"""Synthetic clocks, fake pipes and in-memory channels. No external calls."""
from contextlib import redirect_stdout
from io import StringIO
import unittest
from unittest.mock import patch

import pad_burst
import pad_network
from test_pad_network import Lane as FakeLane


class BurstTest(unittest.TestCase):
    def setUp(self):
        self.control = FakeLane(30100)
        self.video = FakeLane(30101)
        self.now = 0
        self.log = StringIO()

    def advance(self, delay):
        self.now += delay

    def select(self, inputs, write, error, timeout):
        active = [item for item in inputs if item.queue]
        if not active:
            self.advance(timeout)
        return active, [], []

    def run_test(self):
        lanes = [self.control, self.video]
        with patch.object(pad_burst.time, 'monotonic', lambda: self.now), \
                patch.object(pad_burst.time, 'sleep', self.advance), \
                patch.object(pad_burst.select, 'select', self.select), \
                redirect_stdout(self.log):
            pad_burst.burst(lanes, lanes)
        lines = self.log.getvalue().splitlines()
        self.assertEqual(len(lines), 2)
        for name, line in zip(('control', 'video'), lines):
            self.assertRegex(line, '^BURST '+name+r'(?: [a-z0-9_]+=\d+)+$')
        return [dict(field.split('=') for field in line.split()[2:]) for line in lines]

    def test_full_sample(self):
        control, video = self.run_test()
        self.assertEqual(self.now, 37.75)
        for lane, stats, copies, size in ((self.control, control, 1, 68),
                                           (self.video, video, 2, 1188)):
            self.assertEqual(len(set(lane.requests)), 1152)
            self.assertTrue(all(len(marker)==68 for marker in lane.requests))
            self.assertEqual(len(set(lane.responses)), 1152*copies)
            self.assertTrue(all(len(data)==size for data in lane.responses))
            self.assertEqual(int(stats['received']), 1152*copies)
            self.assertEqual(stats['fresh_gap_ms'], '31')
            self.assertEqual(stats['gap_ms'], '31')

    def test_loss_duplicates_and_partial_pipe_reads(self):
        self.control.duplicate = True
        self.video.drop_requests = {2, 3, 4}
        self.video.drop_responses = {3, 4, 5}
        control, video = self.run_test()
        self.assertEqual(control['dup_in'], '1152')
        self.assertEqual(control['dup_out'], '1152')
        self.assertEqual(control['received'], '1152')
        self.assertEqual(video['mac'], '1149')
        self.assertEqual(video['received'], '2295')
        self.assertEqual(video['mac_gap_ms'], '125')
        self.assertEqual(video['gap_ms'], '156')

    def test_video_load_leaves_control_and_upstream_unchanged(self):
        for pipe, video, count in ((self.control, False, 1), (self.video, True, 20)):
            lane = pad_burst.Lane(pipe, pipe, video, 0, loaded=True)
            lane.send()
            lane.echo()
            self.assertEqual([len(data) for data in pipe.requests], [68])
            self.assertEqual(len(set(pipe.responses)), count)
            self.assertTrue(all(len(data)==lane.size for data in pipe.responses))
        with self.assertRaisesRegex(SystemExit, 'requires'):
            pad_network.run(['wan-auto','443','','','','','ip'], loaded=True)

    def test_reversed_and_late(self):
        lane = pad_burst.Lane(self.video, self.video, True, 0)
        with patch.object(pad_burst.time, 'monotonic', lambda: self.now):
            for t in [0, .4]:
                self.now = t
                lane.send()
                lane.echo()
            self.video.stdout.queue.clear()
            for i in (3, 2, 1, 0, 1):
                self.video.stdout.queue.extend(self.video.responses[i])
                self.advance(.01)
                while self.video.stdout.queue:
                    lane.receive()
        self.assertEqual(len(lane.rtt), 4)
        self.assertEqual(lane.duplicate_out, 1)
        self.assertAlmostEqual(lane.fresh_last, .41)
        self.assertEqual(lane.fresh_id, 2)
        self.assertAlmostEqual(lane.last, .44)
        with redirect_stdout(self.log):
            lane.report('video')
        self.assertIn('p50_ms=20 p95_ms=440 p99_ms=440 max_ms=440 slow330=2', self.log.getvalue())

    def test_wrong_source_marker_and_padding(self):
        lane = pad_burst.Lane(self.video, self.video, True, 0)
        lane.send()
        self.video.queue.insert(0, (b'X'*68, self.video.source))
        with self.assertRaisesRegex(SystemExit, 'unexpected local marker'):
            lane.echo()
        lane.echo()
        self.video.queue.append((self.video.requests[0], self.control.source))
        with self.assertRaisesRegex(SystemExit, 'unexpected local source'):
            lane.echo()
        self.video.stdout.queue[-1] ^= 1
        with self.assertRaisesRegex(SystemExit, 'response mismatch'):
            while self.video.stdout.queue:
                lane.receive()

    def test_burst_requires_self_hosted_automatic_route(self):
        with patch.object(pad_network, 'udp', side_effect=RuntimeError('open test socket')) as open_socket:
            for mode, endpoint in [('wan-auto', 'host.pinggy.link'), ('wan-relay', 'ip'),
                                   ('wan-relay', 'udp')]:
                with self.assertRaisesRegex(SystemExit, 'requires'):
                    pad_network.run([mode,'443','','','','',endpoint], burst=True)
            open_socket.assert_not_called()
            for endpoint in ('ip', 'udp'):
                with self.assertRaisesRegex(RuntimeError, 'open test socket'):
                    pad_network.run(['wan-auto','443','','','','',endpoint], burst=True)


if __name__ == '__main__':
    unittest.main()
