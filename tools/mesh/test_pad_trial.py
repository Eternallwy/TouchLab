import contextlib
import io
import queue
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import pad_trial


class TrialTest(unittest.TestCase):
    def test_input_check_reaches_trial_from_cli(self):
        with patch.object(pad_trial, 'run') as start:
            pad_trial.main(['--auto', '--server', 'test', '--udp', '--input-check'])
            start.assert_called_once_with(auto=True, server='test', port=443, udp=True,
                                          gestures_only=False, input_check=True)

    def test_only_exact_enrollment_events_are_retained(self):
        q = queue.Queue()
        pad_trial.phases(io.StringIO(
            "WAN_TLS\nWAN_REQUEST key\nTL_PHASE enrollment-issued\n"
            "WAN_REQUEST control\nWAN_UPGRADE control\nWAN_UPGRADE derp\n"
            "WAN_REQUEST key private\nWAN_TLS private\nWAN_UPGRADE control private\n"
            "WAN_UPGRADE key\nWAN_STREAM_END control private\nTL_PHASE enrollment-expired\n"
            "WAN_REQUEST control"), q)
        self.assertEqual([q.get_nowait()[1] for _ in range(q.qsize())], [
            "wan-tls", "wan-request-key", "enrollment-issued", "wan-request-control",
            "wan-upgrade-control", "wan-upgrade-derp", "enrollment-expired"])

    def test_phase_log_discards_unrelated_output(self):
        q = queue.Queue()
        pad_trial.phases(io.StringIO("irrelevant\nTL_PHASE live-on\nTL4|secret\n"), q)
        self.assertEqual(q.get_nowait()[1], 'live-on')
        self.assertTrue(q.empty())

    def test_phase_schema(self):
        valid = ["app-ready screen-ok control-unconfirmed", "first-frame-ack",
                 "grant-confirm", "grant-scope-changed", "session-ready", "session-edited",
                 "session-control-held", "session-control-restored", "session-swipe-started",
                 "session-swipe-up", "session-swipe-down",
                 "focus-missing", "focus-process", "focus-geometry",
                 "focus-no-window", "focus-no-match", "focus-unsupported", "focus-invalid", "focus-expired",
                 "session-keyboard-request", "session-keyboard-granted",
                 "session-keyboard-resume", "session-keyboard-restored",
                 "mac-p2p 0 0 12 0 2 2",
                 "parallel 40 2 0 7 12 60", "train 50 9 2 46 50782 3",
                 "burst 9 314123 1 2 5678 5", "split 3 12800 92000 140000 380000 620000",
                 "relay-service", "intake 3 4 5 6 7 1", "udp-edge 1 2 3 4 5 6 7 8 9 10 11 12",
                 "udp-listening","mac-udp 123 0 1","udp-flow 32 31 12 14 100 99 0",
                 "pad-tls-ok", "pad-tls-failed", "pad-tls-retry",
                 "mac-discovery 0 0","mac-discovery 1 0","mac-discovery 1 1","stun-configured","stun-unavailable",
                 "flow 30 10 32000 240 100 400", "recovery 4 1 1 0 5 300",
                 "window 12 16 3 23 0 400", "pipeline 31 29 1 35 250 78000",
                 "pipeline 0 0 0 0 0 0", "capture 250 5 1 4 12 20", "encode 54 7 0 42 504 101",
                 "admission 12 334 12 8 7 2", "error registration"]
        bad = ["grant-confirm device", "session-edited text", "live-on private_key",
               "session-control-held device", "session-control-restored 1",
               "no-secret-allowed", "recovery 1 1 1 1 1", "recovery 2 3 4 5 6 7 8",
               "mac-p2p 1 2 3 4 5 3", "mac-p2p 1 2 3 4 1 0 secret",
               "udp-flow 1 2 3 4 5 6", "udp-flow 1 2 3 4 5 6 7 secret","mac-udp 0 1 2",
               "pad-tls-ok 1.2.3.4", "pad-tls-failed private_key",
               "mac-discovery 1 2","mac-discovery 1 1 private_key",
               "flow 1 2 3 4 5 secret", "flow 1 2 3 4 5 -1", "flow 1 2 3 4 5 1234567890123",
               "window 12 16 0 1 2", "window 12 16 0 1 2 3 4", "window 12 16 -1 2 3 4",
               "window 12 16 1 2 3 1234567890123", "window 12 16 3 4 5 6 private_key",
               "window 12 16 0 1 2 ３", "pipeline 1 2 3 4 5", "pipeline 1 2 3 4 5 6 7",
               "pipeline 1 2 3 4 -5 6", "pipeline 1 2 3 4 5 1234567890123",
               "pipeline 1 2 ３ 4 5 6", "pipeline 1 2 3 4 5 6 private_key"]
        for stage in ("capture", "encode", "admission", "train", "burst", "split"):
            bad.extend(f"{stage} 1 2 3 4 5{tail}" for tail in
                       ("", " 6 7", " -6", " 1234567890123", " ６", " 6 private_key"))
        q = queue.Queue()
        pad_trial.phases((f"TL_PHASE {row}\n" for row in valid + bad), q)
        self.assertEqual([q.get_nowait()[1] for _ in range(q.qsize())], valid)

    def simulate(self, first_ack, frames, approval=True, motion='bar', fixture=None):
        tunnel, sampler = Mock(), Mock()
        outputs = ["TL_PHASE registered\n"]
        if approval:
            outputs.append("TL_PHASE approved\n")
        if first_ack:
            outputs.append("TL_PHASE first-frame-ack\n")
        tunnel.stdout = outputs
        tunnel.poll.side_effect = [None] * 5 + [0]
        sampler.sample.return_value = {'begin':1, 'end':1.01, 'counts':f"提交显示 {frames} 帧", 'present':[]}
        with tempfile.TemporaryDirectory() as folder, \
             patch.object(pad_trial.threading,'Thread') as thread, \
             patch.object(pad_trial.time,'sleep'), \
             patch.object(pad_trial.time,'monotonic',side_effect=range(100)), \
             patch.object(pad_trial.subprocess,'Popen') as bar, \
             contextlib.redirect_stdout(io.StringIO()):
            thread.return_value.start.side_effect = lambda: pad_trial.phases(*thread.call_args.kwargs['args'])
            bar.return_value.poll.return_value = None
            pad_trial.measure(Path(folder), tunnel, sampler, motion, fixture)
            if bar.called:
                bar.return_value.terminate.assert_called_once()
                if fixture is not None:
                    self.assertEqual(bar.call_args.args[0], [fixture])
            return bar.call_count, sampler.sample.call_count

    def test_first_ack_and_submission_both_needed(self):
        started, polled = self.simulate(True, 5, motion=None)
        self.assertEqual(started, 0)
        self.assertGreater(polled, 0)
        self.assertEqual(self.simulate(True, 5)[0], 1)
        self.assertEqual(self.simulate(True, 0)[0], 0)
        self.assertEqual(self.simulate(False, 5)[0], 0)
        self.assertEqual(self.simulate(True, 5, False), (0, 0))

    def test_input_fixture_starts_once_after_approval(self):
        self.assertEqual(self.simulate(False, 0, False, motion=None, fixture="input"), (0, 0))
        self.assertEqual(self.simulate(False, 0, motion=None, fixture="input")[0], 1)
        self.assertEqual(self.simulate(True, 1, motion=None, fixture="input")[0], 1)

    def test_early_stop(self):
        tunnel, sampler = Mock(), Mock()
        tunnel.stdout = ['TL_PHASE approved\n', 'TL_PHASE close-lock\n']
        tunnel.poll.return_value = 0
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
            pad_trial.measure(Path(folder), tunnel, sampler, 'bar')
            sampler.sample.assert_not_called()

    def test_unregistered_timeout(self):
        tunnel, sampler = Mock(), Mock()
        tunnel.stdout = []
        tunnel.poll.return_value = None
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()), \
             patch.object(pad_trial.time, 'monotonic', side_effect=[0, 301]):
            pad_trial.measure(Path(folder), tunnel, sampler, 'bar')
            sampler.sample.assert_not_called()
            self.assertFalse((Path(folder)/'motion.log').exists())


if __name__ == '__main__':
    unittest.main()
