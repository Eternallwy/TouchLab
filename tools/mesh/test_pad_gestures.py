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

    def test_initial_stall_does_not_shorten_poll_window(self):
        rows = [poll(i) for i in range(5)]
        rows[1] = (*rows[1][:3], [])
        with redirect_stdout(StringIO()) as output:
            gestures.presentation(rows, 4.0)
        self.assertIn("30 个去重呈现时间戳，按全部采样时间约 7.50 帧/秒", output.getvalue())
        self.assertIn("时间戳覆盖不足", output.getvalue())
        self.assertNotIn("图层呈现 30 帧", output.getvalue())

    def test_changing_only_requires_both_counters_and_no_repeats(self):
        def point(i, edge=0, still=0, keep=0, value=None):
            start, end, counts, pts = poll(i)
            n = i if value is None else value
            counts += (f"三指采样 · 进度变化 {n} 次，边界未变 {edge} 次，区间未变 {still} 次。\n"
                       f"三指发送 · 进度变化 {n} 次，重复保活 {keep} 次。\n")
            return start, end, counts, pts

        def ranges(rows):
            return [(gestures.elapsed(r[0]), gestures.elapsed(r[-1]))
                    for r in gestures.changing_ranges(rows)]

        for reason in ("edge", "still", "keep"):
            rows = [point(i, **{reason: int(i >= 3)}) for i in range(6)]
            self.assertEqual(ranges(rows), [(0, 2), (3, 5)])
        self.assertEqual(ranges([point(i, value=v) for i,v in enumerate((1,2,3,1,2,3))]),
                         [(0, 2), (3, 5)])
        self.assertEqual(ranges([point(0), point(1), poll(2), point(3), point(4)]), [])
        self.assertEqual(ranges([point(0), point(1), point(2, value=1)]), [])

    def test_cli_reports_only_derived_numbers(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            rows = []
            for i in range(4):
                begin, end, counts, present = poll(i)
                counts += "TL4|private_key|10.0.0.42\n"
                counts += f"三指采样 · 进度变化 {8*i} 次，边界未变 {i} 次，区间未变 0 次。\n"
                counts += f"三指发送 · 进度变化 {7*i} 次，重复保活 {i} 次。\n"
                counts += f"443 解码恢复 · 短时衔接 {4*i+1} 帧，等待超限 {i} 次，容量超限 1 次。\n"
                counts += f"443 解码突发 · 扩容接收 {i+2} 帧，溢出时最多 999 字节，跨度最长 999 微秒，近期有输出 {i} 次，无输出 1 次。\n"
                counts += (f"443 组帧 · 大预测帧 {7*i+2} 帧，交付才达 50 ms 共 {i} 次，"
                           f"首片至交付至少 33 ms 共 {2*i} 次，最长 999 ms。\n")
                rows.append(json.dumps(dict(begin=begin, end=end, counts=counts, present=present)))
            (root/"samples.jsonl").write_text("\n".join(rows), encoding="utf-8")
            (root/"phases.log").write_text(
                "100 TL_PHASE pipeline 999 999 999 999 999 999\n"
                "101 TL_PHASE pipeline 31 15 1 8 74 30000\n"
                "101 TL_PHASE capture 253 2 1 4 12 20\n"
                "101 TL_PHASE encode 257 7 1 15 104 101\n"
                "101 TL_PHASE admission 12 334 12 8 7 2\n"
                "101 TL_PHASE parallel 12 2 1 2 8 15\n"
                "101 TL_PHASE train 14 4 1 39 44000 2\n"
                "102 TL_PHASE train 15 3 1 36 46000 1\n"
                "102 TL_PHASE train 999 3 1 36 46000 1 private_key\n"
                "101 TL_PHASE burst 4 128000 0 2 4100 1\n"
                "102 TL_PHASE burst 3 103000 0 1 1500 2\n"
                "102 TL_PHASE burst 999 999 999 999 999 999 private_key\n"
                "101 TL_PHASE split 3 6000 90000 121000 133000 215000\n"
                "102 TL_PHASE split 1 2500 34000 46000 94000 187000\n"
                "102 TL_PHASE split 999 999 999 999 999 999 private_key\n"
                "102 TL_PHASE admission 0 999 0 0 0 0 private_key\n"
                "102 TL_PHASE pipeline 7 8 9 10 11 999 private_key\n"
                "102 TL_PHASE delivery 9 21 7600 2 0 30000\n"
                "102 TL_PHASE recovery 4 1 1 0 40 1\n"
                "103 TL_PHASE delivery 10 12 2000 0 0 0\n"
                "103 TL_PHASE recovery 0 0 0 0 0 0\n"
                "103 TL_PHASE flow 14 6 12000 237 0 500\n", encoding="utf-8")
            for args in ([folder], [folder,"0:3"]):
                with redirect_stdout(StringIO()) as output:
                    gestures.main(args)
                result = output.getvalue()
                self.assertIn("扩容接收 3 帧，溢出时近期有输出 3 次，无输出 0 次", result)
                for expected in ("Pad 组帧 36 帧", "提交 33 帧", "图层呈现 30 帧", "10.00 帧/秒",
                                 "达到 90 帧共 0/2 秒", "并行送编 12 次，峰值 2 帧",
                                 "三指采样变化 24 次，边界未变 3 次", "三指发包进度变化 21 次",
                                 "采集完整画面 31 帧", "送入编码器 15 帧", "编码器丢弃 1 帧",
                                 "各统计段原始完整画面最大间隔 ms [253]", "各统计段送编最大间隔 ms [257]",
                                 "各统计段发送占用 ms [334]", "反馈或恢复等待 ms [2]",
                                 "各统计段编码目标 kbps [500]", "各统计段发包目标 kbps [7600, 2000]",
                                 "各统计段关键帧请求次数 [4, 0]",
                                 "各统计段大预测帧数 [4, 3]", "大预测帧数据发送最长 ms [39, 36]",
                                 "各统计段使用扩展交错次数 [2, 1]", "Mac 预测帧 29 帧，其中大预测帧 7 帧",
                                 "各统计段借用闲置时间提速次数 [2, 1]", "各统计段预计节省发包微秒 [4100, 1500]",
                                 "计时 7 帧，平均数据发送耗时 33.00 ms", "预计累计节省发包时间 5.600 ms",
                                 "各统计段分段调度大预测帧数 [3, 1]", "分段调度数据预计提前微秒 [6000, 2500]",
                                 "分段调度发完数据累计微秒 [90000, 34000]", "分段调度发送字节（含封装） [121000, 46000]",
                                 "所有大预测帧编码负载字节 [133000, 94000]", "所有预测帧编码负载字节 [215000, 187000]",
                                 "分段调度大预测帧 4 帧，从首发到发完数据平均 31.00 ms，含封装共 167000 字节",
                                 "数据预计累计提前 8.500 ms 发完，不代表整帧发送提速",
                                 "所有预测帧编码负载 402000 字节，其中大预测帧 227000 字节",
                                 "短时衔接 12 帧，等待超限 3 次，容量超限 0 次",
                                 "大预测帧 21 帧，交付间隔到组帧时才达 50 ms 共 3 次，首片至交付至少 33 ms 共 6 次",
                                 "中继接收 30000 字节", "Mac 各统计段发送数 [14]"):
                    self.assertIn(expected, result)
                for token in ("TL4", "private_key", "10.0.0.42", "999", folder, "TL_PHASE"):
                    self.assertNotIn(token, result)
            with self.assertRaisesRegex(SystemExit, "起止时间"):
                gestures.main([folder, "nan:2"])


if __name__ == "__main__":
    unittest.main()
