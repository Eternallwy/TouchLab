"""Synthetic counters only. No app, USB or network required."""
import json
from pathlib import Path
import tempfile
import unittest

from pad_report import _relay, _video, summarize


class PadReportTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def write(self, name, contents):
        (self.root / name).write_text(contents, encoding="utf-8")

    def test_screen_and_dependency_counters(self):
        log = ["101 TL_PHASE source 117 1 3 2 27 16",
               "102 TL_PHASE source 108 2 0 1 29 28",
               "102 TL_PHASE display 135 77 25 0 118 15",
               "102 TL_PHASE large 3 2 1 0 117091 440",
               "103 TL_PHASE display 999 1 1 1 1 1 private"]
        result = "\n".join(_relay(log, 100, 104))
        self.assertIn("收到 225 帧，交接前替换 3 帧", result)
        self.assertIn("画面时间戳最长间隔 28 ms", result)
        self.assertIn("刷新回调 118 次", result)
        self.assertIn("已丢弃后提前恢复 1 次", result)
        self.assertNotIn("999", result)
        first = "预测帧恢复 · 依赖失效 14 帧，补片超时 1 次，跨组补片 2 次。"
        last = "预测帧恢复 · 依赖失效 20 帧，补片超时 1 次，跨组补片 3 次。"
        self.assertIn("预测帧恢复中依赖失效 6 帧，补片超时 0 次，跨组补片 1 次。",
                      list(_video(last, first)))

    def test_gestures_only_reports_large_frames_without_motion(self):
        self.trial()
        self.write("gestures-only", "")
        self.write("phases.log", "102 TL_PHASE large 3 2 1 0 117091 440\n"
                   "103 TL_PHASE large 1 1 0 0 133830 125\n")
        result = summarize(self.root)
        self.assertIn("本轮未启动运动条", result)
        self.assertNotIn("运动条采样窗口", result)
        self.assertIn("大关键帧发出 4 次，确认 3 次", result)
        self.assertIn("最大 133830 字节，已结束等待最长 440 ms", result)

    def test_train_sums_period_counts_and_keeps_peaks_separate(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE train 15 1 1 54 71000 1\n"
                   "103.1 TL_PHASE train 21 3 1 36 63000 2\n"
                   "139 TL_PHASE train 35 5 2 43 54000 3\n"
                   "142.2 TL_PHASE train 999 1 1 999 999 999\n")
        motion, session = summarize(self.root).split("本次连接累计")
        self.assertIn("Mac 预测帧 56 帧，其中大预测帧 8 帧", motion)
        self.assertIn("首发到数据发完至少 33 ms 共 3 帧，最长 43 ms，含封装最大 63000 字节", motion)
        self.assertIn("使用扩展交错 5 次", motion)
        self.assertIn("Mac 预测帧 71 帧，其中大预测帧 9 帧", session)
        self.assertIn("至少 33 ms 共 4 帧，最长 54 ms，含封装最大 71000 字节", session)
        self.assertIn("使用扩展交错 6 次", session)

    def test_burst_averages_are_weighted_by_frame_count(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE burst 1 37500 0 0 0 1\n"
                   "103.1 TL_PHASE burst 3 120000 2 0 0 3\n"
                   "139 TL_PHASE burst 1 30000 0 1 2687 0\n"
                   "139.1 TL_PHASE burst 5 175000 1 2 4127 2\n"
                   "142.2 TL_PHASE burst 999 999 999 999 999 999\n")
        motion, session = summarize(self.root).split("本次连接累计")
        self.assertIn("计时 4 帧，平均数据发送耗时 37.50 ms，其中超过 64 片 2 帧", motion)
        self.assertIn("借用闲置时间提速 1 次，预计累计节省发包时间 2.687 ms", motion)
        self.assertIn("因 44 ms 截止时间提速 3 次", motion)
        self.assertIn("计时 10 帧，平均数据发送耗时 36.25 ms，其中超过 64 片 3 帧", session)
        self.assertIn("借用闲置时间提速 3 次，预计累计节省发包时间 6.814 ms", session)
        self.assertIn("因 44 ms 截止时间提速 6 次", session)

    def test_burst_distinguishes_zero_frames_from_missing_telemetry(self):
        self.trial()
        self.assertNotIn("平均数据发送耗时", summarize(self.root))
        self.write("gestures-only", "")
        self.write("phases.log", "103 TL_PHASE burst 0 0 0 0 0 0\n")
        self.assertIn("计时 0 帧，未计算平均耗时", summarize(self.root))

    def test_split_weights_only_scheduled_frames_and_counts_all_payloads(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE split 1 500 22000 42000 30000 75000\n"
                   "103.1 TL_PHASE split 3 6400 84000 123000 125000 194000\n"
                   "139 TL_PHASE split 1 800 32000 51000 41000 87000\n"
                   "139.1 TL_PHASE split 0 0 0 0 34000 80000\n"
                   "142.2 TL_PHASE split 999 999 999 999 999 999\n")
        motion, session = summarize(self.root).split("本次连接累计")
        self.assertIn("分段调度大预测帧 4 帧，从首发到发完数据平均 29.00 ms，含封装共 174000 字节", motion)
        self.assertIn("数据预计累计提前 7.200 ms 发完，不代表整帧发送提速", motion)
        self.assertIn("所有预测帧编码负载 281000 字节，其中大预测帧 166000 字节", motion)
        self.assertIn("分段调度大预测帧 5 帧，从首发到发完数据平均 27.60 ms，含封装共 216000 字节", session)
        self.assertIn("数据预计累计提前 7.700 ms 发完", session)
        self.assertIn("所有预测帧编码负载 436000 字节，其中大预测帧 230000 字节", session)

    def test_split_distinguishes_none_scheduled_from_old_logs(self):
        self.trial()
        self.write("gestures-only", "")
        self.write("phases.log", "103 TL_PHASE burst 1 28000 0 0 0 0\n")
        self.assertNotIn("分段调度", summarize(self.root))
        self.write("phases.log", "103 TL_PHASE split 0 0 0 0 32000 120000\n")
        result = summarize(self.root)
        self.assertIn("分段调度大预测帧 0 帧，未计算平均耗时", result)
        self.assertIn("所有预测帧编码负载 120000 字节，其中大预测帧 32000 字节", result)
        self.assertNotIn("数据预计累计提前", result)

    def test_pad_large_frames_and_decoder_recovery_subtract_counts_only(self):
        first = ("443 解码恢复 · 短时衔接 4 帧，等待超限 0 次，容量超限 2 次。\n"
                 "443 组帧 · 大预测帧 10 帧，交付才达 50 ms 共 3 次，首片至交付至少 33 ms 共 5 次，最长 55 ms。")
        last = ("443 解码恢复 · 短时衔接 11 帧，等待超限 3 次，容量超限 2 次。\n"
                "443 组帧 · 大预测帧 30 帧，交付才达 50 ms 共 5 次，首片至交付至少 33 ms 共 9 次，最长 87 ms。")
        window = "\n".join(_video(last, first))
        self.assertIn("短时衔接 7 帧，等待超限 3 次，容量超限 0 次", window)
        self.assertIn("大预测帧 20 帧，交付间隔到组帧时才达 50 ms 共 2 次，首片至交付至少 33 ms 共 4 次", window)
        self.assertNotIn("最长", window)
        self.assertIn("首片至交付至少 33 ms 共 9 次，全程最长 87 ms", "\n".join(_video(last)))
        self.assertEqual(list(_video(last, "")), [])
        self.assertEqual(list(_video(first, last)), ["部分视频计数重置，未计算该组差值。"] * 2)
        for bad in (" TL4|secret", " 0"):
            self.assertEqual(list(_video("\n".join(line + bad for line in last.splitlines()))), [])

    def test_decoder_overflow_peaks_only_in_full_report(self):
        start = "443 解码突发 · 扩容接收 1 帧，溢出时最多 33333 字节，跨度最长 12000 微秒，近期有输出 0 次，无输出 1 次。"
        end = "443 解码突发 · 扩容接收 4 帧，溢出时最多 55555 字节，跨度最长 14000 微秒，近期有输出 1 次，无输出 3 次。"
        self.assertIn("最多 55555 字节，跨度最长 14000 微秒", next(_video(end)))
        self.assertEqual(list(_video(end, start)), ["443 解码突发 · 扩容接收 3 帧，溢出时近期有输出 1 次，无输出 2 次。"])
        self.assertEqual(list(_video(end, "")), [])

    def test_intake_and_udp_edge_segment_uses_period_deltas_and_peaks(self):
        log = ["103 TL_PHASE intake 999 1 1 1 1 1",
               "103 TL_PHASE udp-edge 999 1 1 1 1 1 1 1 1 1 1 999",
               "103.1 TL_PHASE intake 12 2 4 10 8 7",
               "103.1 TL_PHASE udp-edge 2 1 8 6 3 4 5 14 10 9 7 250",
               "139 TL_PHASE intake 26 1 3 5 4 3",
               "139 TL_PHASE udp-edge 9 2 5 1 4 6 2 12 9 6 8 120",
               "139.1 TL_PHASE intake 999 1 1 1 1 1",
               "139.1 TL_PHASE udp-edge 999 1 1 1 1 1 1 1 1 1 1 999"]
        # Per-period counters belong to (start, end], including the last poll.
        segment = "\n".join(_relay(log, 103, 139))
        for text in ("采集通知最长间隔 26 ms", "有空闲通知 3 次", "时间戳间隔 ≥50 ms 共 7 次",
                     "第二帧初次未放行 15 次，定时复查 12 次，复查后并行送编 10 帧",
                     "Mac 11/3，Pad 13/7", "限流 Mac 7 包、Pad 10 包，内核报告丢弃 7 包",
                     "批处理最长 250 微秒，优先转发 15 包",
                     "请求补齐 26 个外层序号，中继缓存命中 19 片，发出 15 片"):
            self.assertIn(text, segment)
        self.assertNotIn("999", segment)
        self.trial()
        self.write("phases.log", "\n".join(log))
        motion, session = summarize(self.root).split("本次连接累计")
        self.assertIn(segment, motion)
        self.assertIn("采集通知最长间隔 999 ms", session)
        self.assertIn("批处理最长 999 微秒", session)

    def test_intake_ends_at_last_pad_poll_but_udp_edge_includes_relay_tail(self):
        self.trial()
        self.write("gestures-only", "")
        self.write("phases.log", "102 TL_PHASE intake 32 1 0 4 2 1\n"
                   "142.1 TL_PHASE intake 9 2 1 1 1 1\n"
                   "142.2 TL_PHASE intake 999 1 1 1 1 1\n"
                   "140 TL_PHASE udp-edge 1 0 0 0 0 0 0 4 3 2 0 120\n"
                   "144 TL_PHASE udp-edge 2 1 1 1 0 0 0 3 2 1 0 320\n")
        session, relay = summarize(self.root).split("中继全程统计")
        self.assertNotIn("运动条采样窗口", session)
        self.assertIn("采集通知最长间隔 32 ms", session)
        self.assertIn("第二帧初次未放行 5 次，定时复查 3 次，复查后并行送编 2 帧", session)
        self.assertNotIn("999", session)
        self.assertIn("可能包含 Pad 末次采样之后的记录", relay)
        self.assertIn("Mac 3/1，Pad 1/1", relay)
        self.assertIn("请求补齐 7 个外层序号，中继缓存命中 5 片，发出 3 片", relay)

    def test_intake_and_udp_edge_reject_malformed_records(self):
        self.trial()
        log = []
        for kind, count in (("intake", 6), ("udp-edge", 12), ("train", 6), ("burst", 6), ("split", 6)):
            row = f"104 TL_PHASE {kind}" + " 1" * count
            log.extend([row[:-2], row+" 2", row+" private", row+" ", row.replace("104", "104.1234567890"),
                        row.replace("104", "1234567890123")])
            log.extend(row[:-1]+bad for bad in ("-1", "+1", "９", "1234567890123", " 1"))
        self.assertEqual(list(_relay(log, 100, 140)), [])
        self.write("phases.log", "\n".join(log))
        result = summarize(self.root)
        for text in ("采集通知最长间隔", "中继全程统计", "请求补齐", "分段调度", "private"):
            self.assertNotIn(text, result)

    def test_pause_intervals_are_distinct_from_input_and_presentation(self):
        self.write("phases.log", "101 TL_PHASE video-paused\n"
                   "102 TL_PHASE video-resumed private\n"
                   "104.84 TL_PHASE video-resumed\n"
                   "110.5 TL_PHASE video-paused\n111 TL_PHASE video-resumed\n"
                   "115 TL_PHASE video-paused\n")
        result = summarize(self.root)
        self.assertIn("视频暂停后恢复 2 次，合计 4.34 秒，最长 3.84 秒", result)
        self.assertIn("最后一次视频暂停未记录到恢复", result)
        self.assertNotIn("private", result)
        for event in ("100 TL_PHASE video-resumed", "103 TL_PHASE video-paused"):
            self.write("phases.log", "101 TL_PHASE video-paused\n"+event+"\n104 TL_PHASE video-resumed\n")
            self.assertIn("未计算时长", summarize(self.root))

    def test_udp_server(self):
        self.write("phases.log", "101 TL_PHASE udp-flow 80 120 25 15 999 480 1\n"
                   "102 TL_PHASE udp-flow 95 110 30 12 1000 220 0\n"
                   "103 TL_PHASE udp-flow 95 110 30 12 1000 220 0 secret\n")
        result = summarize(self.root)
        self.assertIn("来自 Mac 55 包，最长间隔 95 ms", result)
        self.assertIn("来自 Pad 27 包，最长间隔 120 ms", result)
        self.assertIn("发往 Pad 1999 字节，发往 Mac 700 字节，本地发送失败 1 次", result)

    def test_probe_and_received_bytes_are_separate(self):
        self.trial(p2p=True)
        self.write("phases.log", "101 TL_PHASE mac-route 0 0 2 0 0 0\n"
                   "102 TL_PHASE mac-route 1 0 2 1 0 0\n"
                   "102 TL_PHASE mac-p2p 1 1 14 0 2 2\n"
                   "103 TL_PHASE mac-p2p 1 1 14 5 2 3\n"
                   "103 TL_PHASE mac-route 1 1 3 2 1 0 secret\n"
                   "103 TL_PHASE mac-traffic 0 12345 0\n")
        result = summarize(self.root)
        self.assertIn("Mac 后台探测直连应答小包 1 次、大包 0 次，中继先应答 2 次",result)
        self.assertIn("Mac 累计收包字节数，直连 0，中继 12345",result)
        self.assertIn("累计发出 14、认证收到 0",result)
        self.assertIn("观察到的映射不同",result)
        self.assertIn("Pad 末次公网候选本机 1 个、对端 2 个",result)
        self.assertIn("Pad 后台探测直连应答小包 0 次、大包 0 次，中继先应答 5 次",result)
        self.assertNotIn("secret",result)

    def test_delivery_isolated_from_ordinary_receipts(self):
        self.trial()
        self.write("phases.log", "104 TL_PHASE repair 1 2 3 331 1 2\n"
                   "105 TL_PHASE repair 0 0 3 60 1 4\n"
                   "106 TL_PHASE repair 0 0 3 660 1 4 secret\n"
                   "101 TL_PHASE delivery 50 300 1000 60 2 81000\n"
                   "105 TL_PHASE delivery 6 62 8000 13 1 60400\n"
                   "106 TL_PHASE delivery 7 109 5200 4 0 44000\n"
                   "108 TL_PHASE delivery 8 504 3000 5 0 99999 secret\n")
        motion = summarize(self.root)
        self.assertIn("13 条送达反馈，相对排队延迟峰值 109 ms",motion)
        self.assertIn("5200–8000 kbps，实际补发 17 片，关键帧因组帧时限提速 1 次",motion)
        self.assertIn("60400 字节",motion)
        self.assertIn("跳过未首发 1 片、排队中重复 2 片，预留 6 片，最长排队 331 ms",motion)
        self.assertIn("预测帧接受补片请求 2 次，实际补发 6 片",motion)
        self.assertNotIn("secret",motion)

    def trial(self, timestamps=True, p2p=False):
        self.write("motion.log", "draw 100.0 0\nend 142.0 5000\n")
        self.write("phases.log", "90.5 TL_PHASE first-frame-ack\n91 TL_PHASE live-on\n")
        rows = []
        for n in range(43):
            counts = (f"持续时间 {n*1000} 毫秒。\n组帧 {n*30} 帧，丢弃 2 帧\n提交显示 {n*29} 帧\n"
                      "手势通道 · 最长无有效回执 405 毫秒，恢复成功 1/2 次。\n"
                      "PAD_MESH direct=0 relay=13579 other=0\n"
                      "PAD_ROUTE 0 0 5 0 0 0\n"
                      "空闲确认 1 次，正常心跳回执 67 次，往返中位数 134 毫秒，P95 341 毫秒。\n"
                      "公网终点回执 · 停发后收到 3 次，超时 1 次，首发至回执最长 402 毫秒。\n"
                      "公网迟到回执 · 保留原有效期，心跳 23 次，进度 3 次。\n"
                      "三指保活 · 主动补发 2 次，按住时超时 1 次，最近超时输入回执年龄 331 毫秒，手势回执年龄 330 毫秒，发送最长间隔 30 毫秒。\n"
                      "公网三指终点 · 超过 450 毫秒后确认 2 次。\n"
                      "三指结果查询 · 发起 2 次，完成 1 次，中止 1 次，未确认 0 次。\n"
                      "PAD_PROBE sent=721 sendMaxMs=97 writeMaxMs=4 errors=0 echoes=697 echoMaxMs=728\n"
                      "公网单指移动 · 停发 2 次，新心跳确认 1 次。\n"
                      "443 送显 · 相邻帧分开预约 123 次。\n"
                      "443 时序 · 上帧尚未到期 45 次，间隔不足一次刷新 23 次，积压追赶 12 次。\n"
                      "三指提交 · 收到 5 次，入队 5 次，终点首发 5 次，完成 5 次，中止 0 次，已发未确认 0 次。\n"
                      "三指未发送 · 输入暂停 0 次，无匹配 0 次，参数无效 0 次，排队过期 0 次，前序迟到 0 次，恢复清队 0 次，模式变更 0 次，关闭 0 次，进度中止 0 次。\n"
                      "三指进度回执 100 次，往返中位数 157 ms，P95 200 ms，最长 298 ms。\n"
                      "预演 · 尚无进度回执。Mac 回复完成 0 次，取消 0 次，中止 0 次。\n"
                      "实测 · 进度回执 100 次，往返中位数 157 ms，P95 200 ms，最长 298 ms。"
                      "Mac 回复完成 5 次，取消 0 次，中止 1 次。\n"
                      "断开原因 · TL4|private_key|10.0.0.12\n")
            if p2p:
                counts += "PAD_P2P 1 2 20 1 2 1\n"
            pts = [(n*25+i)*40_000_000 for i in range(25) if not (n == 20 and i in (9, 10))]
            if n == 3:
                pts.append(1)  # Previous poll's buffered frame must be ignored.
            rows.append(dict(begin=100+n, end=100+n+.1, counts=counts,
                             present=pts + pts + [None, 0, 2**63-1] if timestamps else None))
        self.write("samples.jsonl", "\n".join(json.dumps(row) for row in rows))

    def test_auto_route_deltas(self):
        self.trial()
        self.write('phases.log','100 TL_PHASE first-frame-ack\n101 TL_PHASE mac-discovery 1 1\n')
        changes=[]
        for n,raw in enumerate((self.root/'samples.jsonl').read_text().splitlines()):
            row=json.loads(raw)
            row['counts']=row['counts'].replace('direct=0 relay=13579',f'direct={n*1000} relay=13579')
            row['counts']+='PAD_DISCOVERY stun=1 public=0\n'
            changes.append(json.dumps(row))
        self.write('samples.jsonl','\n'.join(changes))
        output=summarize(self.root)
        self.assertIn('直连 36000 字节，中继 0 字节，其他 0 字节',output)
        self.assertIn('Mac 握手时，STUN 配置有，公网 IPv4 候选有',output)
        self.assertIn('Pad 握手时，STUN 配置有，公网 IPv4 候选无',output)

    def split_trial(self, counters):
        self.trial()
        rows = []
        for i, raw in enumerate((self.root / "samples.jsonl").read_text().splitlines()):
            row = json.loads(raw)
            relay, detail = counters(i)
            row["counts"] = row["counts"].replace("direct=0 relay=13579", f"direct={i*100} relay={relay}")
            row["counts"] += detail + "\n"
            rows.append(json.dumps(row))
        self.write("samples.jsonl", "\n".join(rows))

    def test_udp_and_tcp_are_relay_components_not_extra_traffic(self):
        self.split_trial(lambda i: (i*30, f"PAD_UDP udp={i*20} tcp={i*10} fast={int(i >= 10)}"))
        self.write("phases.log", "102.9 TL_PHASE mac-udp 0 0 0\n"
                   "103 TL_PHASE mac-udp 111 222 1\n"
                   "125.2 TL_PHASE mac-udp 125 229 0\n"
                   "139 TL_PHASE mac-udp 131 230 1\n"
                   "139.1 TL_PHASE mac-udp 991 992 0\n")
        motion, session = summarize(self.root).split("本次连接累计")
        for text in ["直连 3600 字节，中继 1080 字节，其他 0 字节",
                     "Pad 中继收包增量（窗口内首末采样相隔 36.00 秒），UDP 720 字节，TCP 360 字节",
                     "Pad 发送策略采样中，快速档 30/37 次",
                     "Mac 中继收包增量（窗口内首末采样相隔 36.00 秒），UDP 20 字节，TCP 8 字节",
                     "Mac 发送策略采样中，快速档 2/3 次"]:
            self.assertIn(text, motion)
        self.assertNotIn("中继 2160", motion)
        self.assertNotIn("991", motion)
        self.assertIn("Pad 相邻采样共 36 段，UDP 与 TCP 同时增量 36 段，发送档位不同 1 段", motion)
        self.assertIn("Mac 相邻采样共 2 段，UDP 与 TCP 同时增量 2 段，发送档位不同 2 段", motion)
        self.assertIn("接收字节数，直连 4200，中继 1260，其他 0", session)
        self.assertIn("其中 Pad 中继收包累计 UDP 840 字节，TCP 420 字节", session)
        self.assertIn("Mac 中继收包累计 UDP 991 字节，TCP 992 字节", session)
        self.assertIn("已计入中继总数", session)

    def test_fast_does_not_imply_udp_relay(self):
        self.split_trial(lambda _: (10, "PAD_UDP udp=5 tcp=5 fast=1"))
        self.write("phases.log", "104 TL_PHASE mac-udp 10 20 1\n138.1 TL_PHASE mac-udp 10 20 1\n")
        motion = summarize(self.root).split("本次连接累计")[0]
        self.assertIn("直连 3600 字节，中继 0 字节", motion)
        self.assertEqual(motion.count("UDP 0 字节，TCP 0 字节"), 2)
        self.assertIn("相隔 34.10 秒", motion)
        self.assertIn("快速档 37/37 次", motion)
        self.assertIn("Pad 相邻采样共 36 段，UDP 与 TCP 同时增量 0 段，发送档位不同 0 段", motion)
        self.assertIn("快速档 2/2 次", motion)

    def test_split_counters_reject_resets_and_bad_snapshots(self):
        self.split_trial(lambda i: (i*30, (f"PAD_UDP udp=0 tcp={i*30} fast=0" if i == 20 else
                                          f"PAD_UDP udp={i*20} tcp={i*10} fast=1")))
        self.write("phases.log", "104 TL_PHASE mac-udp 50 80 1\n"
                   "128 TL_PHASE mac-udp 55 60 0\n139 TL_PHASE mac-udp 100 100 1\n")
        motion = summarize(self.root).split("本次连接累计")[0]
        self.assertIn("Pad 中继分项计数或时间重置", motion)
        self.assertIn("Mac 中继分项计数或时间重置", motion)
        self.assertNotIn("中继收包增量", motion)
        self.assertIn("中继 1080 字节", motion)
        for detail in ["", "PAD_UDP udp=2 tcp=7 fast=1", "PAD_UDP udp=3 tcp=7 fast=1 private_key",
                       "PAD_UDP udp=3 tcp=7 fast=2", "PAD_UDP udp=3 tcp=７ fast=1",
                       "PAD_UDP udp=3 tcp=7 fast=0\nPAD_UDP udp=7 tcp=3 fast=1"]:
            self.split_trial(lambda i: (10, detail if i == 39 else "PAD_UDP udp=3 tcp=7 fast=1"))
            self.assertIn("分项缺失或与总数不符", summarize(self.root))
        self.write("phases.log", "104 TL_PHASE mac-udp 1 2 1\n"
                   "106 TL_PHASE mac-udp 3 4 1 private_key\n108 TL_PHASE mac-udp 9 9 2\n"
                   "111 TL_PHASE mac-udp 10 １２ 0\n119 TL_PHASE mac-udp 1234567890123 4 0\n")
        report = summarize(self.root)
        self.assertIn("Mac 中继分项只有一次采样", report)
        self.assertNotIn("Mac 中继收包增量", report)
        self.assertNotIn("private_key", report)
        self.assertIn("Mac 中继收包累计 UDP 1 字节，TCP 2 字节", report)

    def test_legacy_has_no_transport_inference(self):
        self.trial()
        report = summarize(self.root)
        self.assertNotIn("快速档", report)
        self.assertNotIn("UDP", report)
        self.assertNotIn("TCP", report)

    def test_independent_metrics(self):
        self.trial()
        report = summarize(self.root)
        for text in ["曾开启实测", "组帧 30.00", "提交显示 29.00", "呈现 24.94", "最长 120.0 ms",
                     "超过 100 ms 共 1 次", "恢复成功 1/2", "超时 1 次", "三指进度回执 100 次",
                     "迟到回执未改变原有效期，心跳 23 次，进度 3 次",
                     "按住时超时 1 次", "距上次有效输入回执 331 ms", "实显帧数 P5 25，中位数 25，达到 60 帧共 0 秒",
                     "首发 450 毫秒后确认的三指终点 2 次", "相邻帧分开预约 123 次",
                     "三指结果查询 2 次，完成 1 次，中止 1 次，未确认 0 次",
                     "Pad 探针发起 721 次，最大发送间隔 97 ms，最长写入 4 ms，写入失败 0 次，收到回包 697 次，最大回包间隔 728 ms",
                     "公网单指移动停发 2 次，新心跳确认 1 次",
                     "443 时序 · 上帧尚未到期 45 次，间隔不足一次刷新 23 次，积压追赶 12 次。",
                     "三指提交 · 收到 5 次，入队 5 次，终点首发 5 次，完成 5 次，中止 0 次，已发未确认 0 次。",
                     "三指未发送 · 输入暂停 0 次，无匹配 0 次，参数无效 0 次，排队过期 0 次，前序迟到 0 次，恢复清队 0 次，模式变更 0 次，关闭 0 次，进度中止 0 次。",
                     "接收字节数，直连 0，中继 13579，其他 0",
                     "心跳往返 67 次，中位数 134 ms，P95 341 ms",
                     "实测三指手势，Mac 回复完成 5 次", "预演三指手势，Mac 回复完成 0 次"]:
            self.assertIn(text, report)
        for private in ("TL4", "private_key", "10.0.0.12"):
            self.assertNotIn(private, report)
        self.assertIn("预演三指手势，Mac 回复完成 0 次，取消 0 次，中止 0 次。尚无进度回执。", report)

    def test_rtt_by_mode(self):
        counts = ("持续时间 3150 毫秒。\n"
                  "预演 · 进度回执 7 次，往返中位数 84 ms，P95 88 ms，最长 90 ms。"
                  "Mac 回复完成 2 次，取消 0 次，中止 0 次。\n"
                  "实测 · 进度回执 8 次，往返中位数 124 ms，P95 199 ms，最长 201 ms。"
                  "Mac 回复完成 1 次，取消 1 次，中止 0 次。")
        self.write("samples.jsonl", json.dumps(dict(begin=101, end=101.1, counts=counts)))
        rows = summarize(self.root).splitlines()
        self.assertTrue(any(s.startswith("实测三指") and "进度回执 8 次，往返中位数 124 ms，P95 199 ms，最长 201 ms" in s for s in rows))
        self.assertTrue(any(s.startswith("预演三指") and "进度回执 7 次，往返中位数 84 ms，P95 88 ms，最长 90 ms" in s for s in rows))

    def test_enrollment_excludes_preflight_and_is_not_approval(self):
        self.write("phases.log", "1 TL_PHASE wan-upgrade-control\n2 TL_PHASE enrollment-issued\n"
                   "243 TL_PHASE registered\n308 TL_PHASE wan-request-control\n"
                   "308.2 TL_PHASE wan-upgrade-control\n309 TL_PHASE wan-upgrade-control private\n")
        report = summarize(self.root)
        self.assertIn("Mac 注册发生在签发后 241.0 秒", report)
        self.assertIn("公网控制协议升级发生在签发后 306.2 秒", report)
        self.assertIn("尚未收到 Pad 的配对请求", report)
        self.assertNotIn("private", report)

    def test_product_authorization_and_rendering_are_independent(self):
        request = "1 TL_PHASE requested\n2 TL_PHASE grant-confirm\n3 TL_PHASE grant-scope-changed\n"
        self.write("phases.log", request + "4 TL_PHASE approved private_key\n")
        report = summarize(self.root)
        self.assertIn("本轮未完成授权", report)
        self.assertIn("已提交授权选择", report)
        self.assertIn("显示器配置发生变化", report)
        self.assertNotIn("private_key", report)
        self.write("phases.log", request + "5 TL_PHASE approved\n6 TL_PHASE session-target\n"
                   "7 TL_PHASE session-rendered\n8 TL_PHASE session-ready private_key\n")
        report = summarize(self.root)
        self.assertNotIn("本轮未完成授权", report)
        self.assertIn("渲染回执 1 次", report)
        self.assertIn("操作状态确认 0 次", report)

    def test_control_holds_distinct_from_restarts_and_video_pauses(self):
        self.write("phases.log", "1 TL_PHASE session-target\n2 TL_PHASE capture-started\n"
                   "3 TL_PHASE session-control-held\n3.4 TL_PHASE session-control-restored\n"
                   "4 TL_PHASE session-rejected\n5 TL_PHASE session-control-held\n"
                   "6 TL_PHASE session-control-restored private_key\n7 TL_PHASE video-paused\n"
                   "8 TL_PHASE session-swipe-started\n9 TL_PHASE session-swipe-started extra\n"
                   "10 TL_PHASE session-swipe-up\n11 TL_PHASE session-swipe-down extra\n")
        report = summarize(self.root)
        self.assertIn("开始观察三指切换 1 次", report)
        self.assertIn("确认仅目标屏切换 0 次", report)
        self.assertIn("提交三指上滑 1 次", report)
        self.assertIn("提交三指下滑 0 次", report)
        self.assertIn("暂停输入 2 次，沿用原画面恢复控制 1 次", report)
        self.assertIn("启动采集 1 次，暂停视频 1 次，拒绝编辑 1 次", report)
        self.assertNotIn("private_key", report)

    def test_pad_recovery_counters_are_optional_and_bounded(self):
        counts = "持续时间 1 秒\nPAD_SESSION frame=3 control=3 focus=4 edited=10 rejected=1 ime=4 imeMaxMs=307"
        extra = " inputPauses=2 autoResume=0 earlyTarget=1"
        def report(suffix):
            self.write("samples.jsonl", json.dumps(dict(begin=1, end=2, counts=counts+suffix)))
            return summarize(self.root)
        self.assertIn("编辑确认 10 次", report(""))
        self.assertNotIn("Pad 暂停输入", report(""))
        self.assertNotIn("手动请求键盘", report(""))
        keyboard = "\nPAD_KEYBOARD keyboardRequests=7 manualIme="
        self.assertIn("Pad 手动请求键盘 7 次，手动打开输入法 5 次。", report(keyboard+"5"))
        for value in ("5 private", "-1", "５", "1234567890123"):
            self.assertNotIn("手动请求键盘", report(keyboard+value))
        self.assertNotIn("空闲时未弹出", report(extra))
        self.assertIn("空闲时未弹出暂停提示即恢复 1 次", report(extra+" quietResumes=1"))
        self.assertNotIn("空闲时未弹出", report(extra+" quietResumes=1 hidden"))
        self.assertIn("Pad 暂停输入 2 次，自动请求新画面 0 次，提前收到新画面通知并跳过恢复请求 1 次", report(extra))
        for tail in (" secret", "234567890123", "１"):
            self.assertNotIn("Pad 暂停输入", report(extra+tail))

    def test_no_surface_timestamps(self):
        self.trial(False)
        report = summarize(self.root)
        self.assertIn("组帧 30.00", report)
        self.assertIn("无法确认实际呈现帧率", report)

    def test_partial_or_missing(self):
        self.assertIn("没有本轮 Pad", summarize(self.root))
        self.write("phases.log", "TL_PHASE live-on\n10 TL_PHASE live-on private_key\n")
        self.write("samples.jsonl", 'null\n[]\n{"begin":null}\n{"counts":"private_key"')
        report = summarize(self.root)
        self.assertIn("未记录到 Mac 开启实测", report)
        self.assertNotIn("private_key", report)
        self.trial()
        for partial in ("draw 100\n", "draw 100\nend 111 40", "draw 100\nend invalid"):
            self.write("motion.log", partial)
            self.assertIn("未计算帧率", summarize(self.root))

    def test_missing_poll_window(self):
        self.trial()
        rows = (self.root / "samples.jsonl").read_text().splitlines()
        self.write("samples.jsonl", "\n".join(rows[:12] + rows[19:]))
        self.assertIn("未计算帧率", summarize(self.root))

    def test_motion_window_and_session_totals_are_independent(self):
        self.trial()
        # Effective Pad poll interval is (103,139], not the entire [100,142] bar.
        self.write("phases.log", "101.0 TL_PHASE first-frame-ack\n"
                   "102 TL_PHASE flow 0 0 0 0 999 0\n"
                   "103 TL_PHASE recovery 99 99 99 99 99 99\n"
                   "103.1 TL_PHASE flow 10 6 6364 234 141 400\n"
                   "103.1 TL_PHASE recovery 4 1 1 2 52 55\n"
                   "104 TL_PHASE recovery 1 2 3 4 5 private_key\n"
                   "139 TL_PHASE flow 4 1 63 67 13 400\n"
                   "139 TL_PHASE recovery 3 2 2 0 4 8\n"
                   "139.1 TL_PHASE flow 0 0 0 0 999 0\n"
                   "139.1 TL_PHASE recovery 99 99 99 99 99 99\n"
                   "144 TL_PHASE close-timeout\n")
        rows = []
        for i, raw in enumerate((self.root/"samples.jsonl").read_text().splitlines()):
            s = json.loads(raw)
            s["counts"] = s["counts"].replace("丢弃 2 帧", f"丢弃 {i} 帧，恢复 1 片，"
                f"请求关键帧 {2*i} 次，其中静止补帧实际发送 1 次")
            s["counts"] += (f"短时突发额外接收 7 帧，解码队列溢出 {i//10} 次。\n"
                            f"443 恢复 · 同一进度重复请求 {i} 次，延时补齐预测帧 {i} 帧，关键帧 3 帧。\n"
                            f"最近一次实时连接 · 平板发起 {i//15} 次，提交 0 次，取消 0 次。\n"
                            f"画面状态回执 · 最长间隔 91 毫秒，超时遮蔽 {i//40} 次。\n"
                            "显示选项 · 匀速，对齐提交 7 帧，刷新周期 6944 微秒。")
            rows.append(json.dumps(s))
        self.write("samples.jsonl", "\n".join(rows))
        motion, session = summarize(self.root).split("本次连接累计")
        for needle in ["连接超时", "窗口内新发起三指手势 2 次", "窗口内视频超时遮蔽 0 次",
                       "组帧丢弃 36 帧，关键帧请求 72 次", "解码队列溢出 3 次",
                       "同一进度重复请求 36 次", "发送受限约 154 ms", "收到关键帧请求反馈 7 次",
                       "请求重编码 3 次", "成功发出关键帧 3 帧", "发送失败 2 帧",
                       "等待关键帧确认约 56 ms", "主动限速约 63 ms", "显示模式为匀速"]:
            self.assertIn(needle, motion)
        for text in ("private_key", "999", "标准", "已开启实测"):
            self.assertNotIn(text, motion)
        self.assertIn("组帧丢弃 42 帧，关键帧请求 84 次", session)
        self.assertIn("解码队列溢出 4 次", session)
        self.assertIn("Pad 三指合计发起 2 次，提交 0 次，取消 0 次", session)
        self.assertIn("超时遮蔽 1 次", session)
        self.assertNotIn("发送窗口统计", motion)  # Older Mac build.

    def test_window_gauges_and_deltas_are_scoped_to_motion(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE window 16 16 999 999 999 999\n"
                   "103.1 TL_PHASE window 14 16 2 7 24 0\n"
                   "104 TL_PHASE window 13 14 5 8 -1 0\n"
                   "108 TL_PHASE window 16 16 1 2 3 4 private_key\n"
                   "139 TL_PHASE window 12 14 4 17 5 8\n"
                   "139.1 TL_PHASE window 16 16 999 999 999 999\n")
        motion, session = summarize(self.root).split("本次连接累计")
        for text in ("发送窗口统计共 2 段", "上限为 12 帧", "最高上限为 16 帧",
                     "使用额外额度发送 6 帧", "有效组帧回执 24 次",
                     "帧数上限受限约 29 ms", "字节上限受限约 8 ms"):
            self.assertIn(text, motion)
        self.assertNotIn("private_key", motion)
        self.assertNotIn("发送窗口统计", session)
        self.assertNotIn("Mac 发送受限约", motion)  # No flow samples to infer a total.

    def test_pipeline_counts_and_worst_callback_use_only_the_motion_window(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE pipeline 999 999 999 999 999 999\n"
                   "103.1 TL_PHASE pipeline 42 25 2 51 42 13000\n"
                   "104 TL_PHASE pipeline 1 2 3 4 -5 6\n"
                   "105 TL_PHASE pipeline 1 2 ３ 4 5 6\n"
                   "108 TL_PHASE pipeline 1 2 3 4 5 6 private_key\n"
                   "139 TL_PHASE pipeline 31 28 1 16 87 12345\n"
                   "139.1 TL_PHASE pipeline 999 999 999 999 999 999\n")
        motion, session = summarize(self.root).split("本次连接累计")
        for text in ("采集与编码统计共 2 段", "采集完整画面 73 帧", "送入编码器 53 帧",
                     "编码器丢弃 3 帧", "编码回调最长 51 ms", "逐包发送累计 129 ms",
                     "含封装共发送 25345 字节"):
            self.assertIn(text, motion)
        for text in ("999", "private_key", "Mac 发送受限约"):
            self.assertNotIn(text, motion)
        self.assertNotIn("采集与编码统计", session)

    def test_capture_encode_and_admission_use_motion_peaks_and_totals(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE capture 999 999 999 999 999 999\n"
                   "104 TL_PHASE capture 270 4 1 3 10 18\n"
                   "104 TL_PHASE encode 64 1 0 20 212 100\n"
                   "104 TL_PHASE admission 1 2 3 4 5 6\n"
                   "105 TL_PHASE encode 999 1 2 3 4 5 private_key\n"
                   "105 TL_PHASE capture 999 1 2 ３ 4 5\n"
                   "105 TL_PHASE admission 999 1 2 3 4 -5\n"
                   "139 TL_PHASE capture 90 2 0 5 2 21\n"
                   "139 TL_PHASE encode 345 4 2 10 156 18\n"
                   "139 TL_PHASE admission 10 20 30 40 50 60\n"
                   "139.1 TL_PHASE admission 999 999 999 999 999 999\n")
        motion, session = summarize(self.root).split("本次连接累计")
        for text in ("原始完整画面回调间隔最长 270 ms，≥50 ms 共 6 次，其中 ≥250 ms 共 1 次",
                     "编码进行中覆盖待送画面 8 帧，其他时段覆盖 12 帧", "送编时距采集最长 21 ms",
                     "送编间隔最长 345 ms，≥50 ms 共 5 次，其中 ≥250 ms 共 2 次",
                     "编码回调 30 次，送编至回调累计 368 ms，帧率定时等待累计 118 ms",
                     "等待发送窗口 11 ms，发送占用 22 ms，待发队列 33 ms",
                     "等待尾包 44 ms，主动限速 55 ms，反馈或恢复 66 ms"):
            self.assertIn(text, motion)
            self.assertNotIn(text, session)
        self.assertNotIn("999", motion)
        self.assertNotIn("private_key", motion)

    def test_pipeline_absent_or_all_zero_counters(self):
        self.trial()
        self.assertNotIn("采集与编码统计", summarize(self.root))  # Older Mac build.
        self.write("phases.log", "110 TL_PHASE pipeline 1 2 3 4 5 1234567890123\n"
                   "112 TL_PHASE pipeline 0 0 0 0 0 0\n")
        result = summarize(self.root)
        self.assertIn("采集与编码统计共 1 段", result)
        for text in ("原始完整画面回调间隔", "送编间隔最长", "送编前等待"):
            self.assertNotIn(text, result)
        self.assertIn("采集完整画面 0 帧", result)
        self.assertIn("编码回调最长 0 ms", result)
        self.assertIn("含封装共发送 0 字节", result)

    def test_window_absent_or_all_zero_counters(self):
        self.trial()
        self.write("phases.log", "103 TL_PHASE window 12 12 0 0 0 0\n"
                   "110 TL_PHASE window 12 12 1 2 3 1234567890123\n")
        self.assertNotIn("发送窗口统计", summarize(self.root))
        self.write("phases.log", "110 TL_PHASE window 12 12 0 0 0 0\n")
        self.assertIn("使用额外额度发送 0 帧", summarize(self.root))

    def test_mode_change_and_clock_reset(self):
        self.trial()
        rows = [json.loads(s) for s in (self.root/"samples.jsonl").read_text().splitlines()]
        for row, mode in ((rows[10], "标准"), (rows[20], "匀速")):
            row["counts"] += f"显示选项 · {mode}，对齐提交 0 帧，刷新周期 0 微秒。"
        self.write("samples.jsonl", "\n".join(map(json.dumps, rows)))
        report = summarize(self.root)
        self.assertIn("混用多个模式", report)
        self.assertNotIn("发送受限", report)
        self.assertNotIn("主动限速", report)
        rows[15]["counts"] = "持续时间 5 毫秒。"
        self.write("samples.jsonl", "\n".join(map(json.dumps, rows)))
        self.assertIn("计时重置", summarize(self.root))


if __name__ == "__main__":
    unittest.main()
