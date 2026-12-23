"""Pure fixtures. Every subprocess invocation is intercepted."""
import subprocess
import unittest
from unittest.mock import patch

import pad_sampler


HEADER = "ACTIVITY dev.leo.touchlab/.MainActivity xyz\n    TouchLab  "
DURATION = "持续时间 3863 毫秒，低延迟 Wi-Fi 已请求。"
DISPLAY = "提交显示 9 帧，解码前丢弃 1 帧，跳过旧输出 2 帧，解码异常 0 次。"
LIVE = HEADER + DURATION + "\n" + DISPLAY
LAYER = "SurfaceView[dev.leo.touchlab/.MainActivity](BLAST)#123"
OK = ["23046RP50C", "liuqin", "package:/data/app/dev.leo.touchlab/base.apk"]


class PadSamplerTest(unittest.TestCase):
    def setUp(self):
        stub = patch.object(pad_sampler.subprocess, "check_output")
        self.usb = stub.start()
        self.addCleanup(stub.stop)
        self.sampler = pad_sampler.PadSampler()

    def test_device_and_app_required(self):
        for replies in (["other"], ["23046RP50C", "other"], OK[:2] + [""]):
            self.usb.side_effect = replies
            with self.assertRaises(RuntimeError):
                self.sampler.check()

    def test_empty_session_and_previous_connection(self):
        self.usb.side_effect = OK + [HEADER + "无实时连接\n前一次连接摘要\n" + DURATION + "\n" + DISPLAY]
        self.sampler.check()
        row = self.sampler.sample()
        self.assertFalse(row["counts"])
        self.assertEqual(row["present"], [])
        self.assertLessEqual(row["begin"], row["end"])
        self.assertEqual(self.usb.call_count, 4)
        for call in self.usb.call_args_list:
            self.assertEqual(call.args[0][:3], ["adb", "-d", "shell"])
            self.assertNotIn("touchlab-last-stats", call.args[0][-1])

    def test_numeric_templates_only(self):
        rows = [
            DURATION, DISPLAY,
            "组帧 20 帧，丢弃 3 帧，恢复 1 片，请求关键帧 3 次，其中静止补帧实际发送 1 次",
            "手势通道 · 最长无有效回执 304 毫秒，恢复成功 0/0 次。空闲心跳补发 11 次。",
            "公网终点回执 · 停发后收到 1 次，超时 0 次，首发至回执最长 310 毫秒。",
            "公网迟到回执 · 保留原有效期，心跳 23 次，进度 3 次。",
            "公网三指终点 · 超过 450 毫秒后确认 2 次。",
            "三指结果查询 · 发起 2 次，完成 1 次，中止 1 次，未确认 0 次。",
            "PAD_PROBE sent=715 sendMaxMs=94 writeMaxMs=1 errors=0 echoes=699 echoMaxMs=740",
            "公网单指移动 · 停发 2 次，新心跳确认 1 次。",
            "443 送显 · 相邻帧分开预约 123 次。",
            "443 时序 · 上帧尚未到期 45 次，间隔不足一次刷新 23 次，积压追赶 12 次。",
            "三指提交 · 收到 5 次，入队 5 次，终点首发 5 次，完成 5 次，中止 0 次，已发未确认 0 次。",
            "三指未发送 · 输入暂停 0 次，无匹配 0 次，参数无效 0 次，排队过期 0 次，前序迟到 0 次，恢复清队 0 次，模式变更 0 次，关闭 0 次，进度中止 0 次。",
            "手势通道 · 最长无有效回执 1320 毫秒，恢复成功 1/1 次。最近触发原因为终点首发后 800 毫秒未确认。空闲心跳补发 55 次。",
            "预演 · 尚无进度回执。Mac 回复完成 0 次，取消 0 次，中止 0 次。",
            "实测 · 进度回执 9 次，往返中位数 31 ms，P95 72 ms，最长 88 ms。Mac 回复完成 1 次，取消 0 次，中止 0 次。",
            "最近一次实时连接 · 平板发起 1 次，提交 1 次，取消 0 次。",
            "画面状态回执 · 最长间隔 203 毫秒，超时遮蔽 0 次。",
            "443 恢复 · 同一进度重复请求 3 次，延时补齐预测帧 1 帧，关键帧 2 帧。",
            "组帧超时 · 缺前序 1 次，预测帧 2 次，关键帧 0 次。窗口挤出 0 次，宽限补齐 3 帧，其中单帧延长补齐 2 帧。",
            "关键帧 3 帧，首片到补齐至少 33 ms 共 1 帧，后续起发间隔至少 33 ms 共 2 次。",
            "连续帧 21 对，起发间隔合计 701 ms，另有起发相隔至少 250 ms 共 3 对。",
            "连续帧交付间隔至少 50 ms 共 3 次，起发已达 1 次，首片才达 2 次，组帧交付才达 0 次，最长 74 ms。另有跳号长间隔 4 次。",
            "PAD_MESH direct=0 relay=1333 other=0",
            "PAD_DISCOVERY stun=1 public=1",
            "443 传输 · 屏幕报告 144 Hz，匀速预约累计 40 ms，最长 1000 微秒。",
        ]
        raw = HEADER + "无实时连接\n" + HEADER + "\n".join(rows)
        raw += "\n" + DISPLAY + " TL4|secret\n实测 · 10.0.0.10\nPAD_MESH direct=0 relay=secret other=0"
        raw += "\n443 恢复 · 同一进度重复请求 3 次，延时补齐预测帧 1 帧，关键帧 2 帧。secret"
        raw += "\n前一次连接摘要\n" + DISPLAY
        self.assertEqual(pad_sampler._counts(raw), "\n".join(rows))

    def test_timestamp_baseline_and_deduplication(self):
        layers = "\n".join(["Background for " + LAYER, LAYER + " ; echo no",
                            "RequestedLayerState{" + LAYER + " parentId=123}"])
        self.usb.side_effect = OK + [
            LIVE, layers, "0 101 100",
            LIVE, "16666666\n0 101 100\n0 108 106\n0 107 105\n0 108 106\n0 9223372036854775807 101\n0 123 125\n0 120 0",
            LIVE, "0 108 106\n0 109 108",
            HEADER + "无实时连接",
            LIVE, layers, "0 201 200",
        ]
        self.assertEqual([self.sampler.sample()["present"] for _ in range(5)],
                         [[], [107, 108], [109], [], []])
        for call in self.usb.call_args_list:
            self.assertNotIn("echo no", call.args[0][-1])

    def test_transport_error_is_sanitized(self):
        for error in (subprocess.TimeoutExpired("secret", 6), OSError("secret"),
                      subprocess.CalledProcessError(1, "secret")):
            self.usb.side_effect = error
            with self.assertRaises(RuntimeError) as got:
                self.sampler.sample()
            self.assertNotIn("secret", str(got.exception))


if __name__ == "__main__":
    unittest.main()
