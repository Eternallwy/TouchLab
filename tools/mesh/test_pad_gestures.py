"""Synthetic polls and local counters only."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import tempfile
import unittest

import pad_gestures as gestures


def poll(i, stroke=1, completed=0, cancelled=0, progress=None, recoveries="0/0"):
    progress = i+1 if progress is None else progress
    counts = (f"持续时间 {1000*i} 毫秒。\n"
              f"手势通道 · 最长无有效回执 150 毫秒，恢复成功 {recoveries} 次。\n"
              f"最近一次实时连接 · 平板发起 {stroke} 次，提交 {completed} 次，取消 {cancelled} 次。\n"
              f"三指进度回执 {progress} 次，往返中位数 180 ms，P95 250 ms，最长 295 ms。\n"
              f"组帧 {12*i} 帧\n提交显示 {11*i} 帧\n"
              f"PAD_MESH direct=0 relay={10000*i} other=0\n")
    pts = [(10*i+j)*100_000_000 for j in range(1,11)]
    return (100+i, 100.1+i, counts, pts + pts + [None, 0, 2**63-1])


class PadGestureTests(unittest.TestCase):
    def windows(self, polls):
        return [(gestures.elapsed(r[0]), gestures.elapsed(r[-1]))
                for r in gestures.active_ranges(polls)]

    def test_open_stroke_only(self):
        rows = [poll(0, stroke=0)] + [poll(i) for i in range(1,5)] + [poll(5, completed=1)]
        self.assertEqual(self.windows(rows), [(1,4)])
        self.assertEqual(self.windows(rows[:3]), [])  # Only two active polls.
        self.assertEqual(self.windows([poll(i, stroke=2) for i in range(5)]), [])

    def test_stalled_progress_then_recovery(self):
        rows = [poll(i, progress=p) for i,p in enumerate([1,4,5,5,5,7,9])]
        self.assertEqual(self.windows(rows), [(0,2), (4,6)])
        rows += [poll(7, recoveries="0/1")] + [poll(i, recoveries="1/1") for i in range(8,11)]
        self.assertEqual(self.windows(rows), [(0,2), (4,6), (8,10)])

    def test_cancel_and_new_stroke_without_terminal_poll(self):
        first = [poll(i) for i in range(3)]
        second = [poll(i, stroke=2, cancelled=1) for i in range(4,8)]
        self.assertEqual(self.windows(first + [poll(3, cancelled=1)] + second), [(0,2), (4,7)])
        self.assertEqual(self.windows(first + second), [(0,2), (4,7)])

    def test_time_gap_and_counter_reset(self):
        self.assertEqual(self.windows([poll(i) for i in (0,1,2,5,6,7)]), [(0,2), (5,7)])
        self.assertEqual(self.windows([poll(i, progress=p) for i,p in enumerate([1,3,4,1,2,4])]),
                         [(0,2), (3,5)])
        self.assertIsNone(gestures.delta([poll(1), poll(0)], gestures.PROGRESS))

    def test_route_rates_follow_received_bytes(self):
        for relay in (0, 1000):
            rows = []
            for i in range(4):
                start, end, counts, present = poll(i)
                counts = counts.replace(f"direct=0 relay={10000*i}", f"direct={10000*i} relay={relay*i}")
                rows.append((start, end, counts, present))
            with redirect_stdout(StringIO()) as output:
                gestures.analyze(rows, [])
            self.assertIn("直连接收 30000 字节，约 80.0 kbps", output.getvalue())
            self.assertEqual("中继接收" in output.getvalue(), bool(relay))
            self.assertNotIn("其他接收", output.getvalue())

    def test_cli_reports_only_derived_numbers(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            rows = []
            for i in range(4):
                begin, end, counts, present = poll(i)
                counts += "TL4|private_key|10.0.0.42\n"
                rows.append(json.dumps(dict(begin=begin, end=end, counts=counts, present=present)))
            (root/"samples.jsonl").write_text("\n".join(rows), encoding="utf-8")
            (root/"phases.log").write_text(
                "100 TL_PHASE pipeline 999 999 999 999 999 999\n"
                "101 TL_PHASE pipeline 31 15 1 8 74 30000\n"
                "102 TL_PHASE pipeline 7 8 9 10 11 999 private_key\n"
                "103 TL_PHASE flow 14 6 12000 237 0 500\n", encoding="utf-8")
            for args in ([folder], [folder,"0:3"]):
                with redirect_stdout(StringIO()) as output:
                    gestures.main(args)
                result = output.getvalue()
                for expected in ("Pad 组帧 36 帧", "提交 33 帧", "图层呈现 30 帧", "10.00 帧/秒",
                                 "采集完整画面 31 帧", "送入编码器 15 帧", "编码器丢弃 1 帧",
                                 "中继接收 30000 字节", "Mac 各统计段发送数 [14]"):
                    self.assertIn(expected, result)
                for token in ("TL4", "private_key", "10.0.0.42", "999", folder, "TL_PHASE"):
                    self.assertNotIn(token, result)
            with self.assertRaisesRegex(SystemExit, "起止时间"):
                gestures.main([folder, "nan:2"])


if __name__ == "__main__":
    unittest.main()
