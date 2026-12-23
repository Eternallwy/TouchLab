"""Offline fixtures only. Never invoke adb."""
import contextlib
import io
import unittest
from unittest.mock import patch
import pad_gestures as pad


class ProbeTests(unittest.TestCase):
    def test_device_guard(self):
        match = "sample device usb:abc model:23046RP50C transport_id:7"
        for row in ["", "sample unauthorized", match + "\n" + match, match.replace(pad.MODEL, "other")]:
            with patch.object(pad, "adb", return_value=row) as call:
                with self.assertRaises(pad.Unavailable):
                    pad.connect()
                call.assert_called_once_with("devices", "-l")
        with patch.object(pad, "adb", side_effect=[match, "wrong"]) as call:
            with self.assertRaises(pad.Unavailable):
                pad.connect()
            self.assertEqual(call.call_count, 2)

    def test_no_foreground(self):
        commands = []
        def read(cmd):
            commands.append(cmd)
            return "0"
        with self.assertRaises(pad.Unavailable):
            pad.observe(read)
        self.assertEqual(len(commands), 1)
        self.assertTrue(commands[0].startswith("dumpsys window"))

    def test_scope(self):
        msg = ("Channel [Gesture Monitor] MultiFinger is stealing input gesture "
               "for device 2 from [a6 dev.leo.touchlab/.MainActivity]")
        def line(m, stamp="1700000000.268", pid="77", tag="InputDispatcher"):
            return f"{stamp} {pid} 81 I {tag}: {m}"
        lines = [line(msg, "1699999999.999"), line(msg, "1700000020.000"), line(msg, pid="5"),
                 line(msg.replace("touchlab/", "touchlab.extra/")), line(msg.replace("dev.leo", "other")),
                 line("dev.leo.touchlab ACTION_CANCEL"), line(msg),
                 line("possible three_gesture_down private-text", tag="MiuiMultiFingerGestureManager")]
        events = pad.summarize("\n".join(lines), 1700000000, 1700000020, "77")
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0][0], 268)
        self.assertIn("明确从触界", events[0][1])
        self.assertIn("多指手势", events[0][1])
        self.assertIn("同期系统标签", events[1][1])
        self.assertNotIn("private-text", str(events))
        self.assertNotIn("MainActivity", str(events))

    def test_read_only(self):
        def fake(*args):
            if args == ("devices", "-l"):
                return "sample device usb:abc model:23046RP50C transport_id:7"
            if args == ("-d", "get-serialno"):
                return "sample"
            self.assertEqual(args[:3], ("-t", "7", "shell"))
            cmd = args[3]
            if cmd.startswith("settings --user current get system "):
                self.assertIn(cmd.split()[-1], pad.KEYS)
                return "private-text"
            if cmd.startswith("dumpsys window windows | grep "):
                return "1"
            if cmd.startswith("logcat "):
                self.assertIn("--pid=77 -t 1700000001.000", cmd)
                self.assertTrue(cmd.endswith("'*:S'"))
                return ""
            return {"getprop ro.product.model":pad.MODEL, "pidof system_server":"77", "date +%s":"1700000000"}[cmd]
        output = io.StringIO()
        with patch.object(pad, "adb", side_effect=fake), patch.object(pad.time,"sleep"), contextlib.redirect_stdout(output):
            read = pad.connect()
            pad.check_settings(read)
            pad.observe(read)
        self.assertNotIn("private-text", output.getvalue())
        self.assertIn("不能据此排除", output.getvalue())


if __name__ == "__main__":
    unittest.main()
