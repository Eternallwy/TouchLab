"""Inspect numeric counters in saved Pad trials, without device or network access.

python3 -B tools/mesh/pad_gestures.py <run_folder> [156.56:166.24 170:173]
Automatic windows require a single open three-finger stroke and rising progress
counts at consecutive polls. Explicit ranges snap to the nearest available polls.
Use --changing-only for subranges where all observed input samples changed
progress and no repeat was sent. Polls cannot prove uninterrupted movement.
"""
import argparse
from bisect import bisect_left
import math
from pathlib import Path
import re
from statistics import median

import pad_report as report

PROGRESS = r"^三指进度回执 # 次"
DURATION = r"^持续时间 # 毫秒"
MOTION = r"^三指采样 · 进度变化 # 次，边界未变 # 次，区间未变 # 次。$"
SENT = r"^三指发送 · 进度变化 # 次，重复保活 # 次。$"


def field(sample, pattern):
    # Never emit a diagnostic line, a device identifier, or unbounded numbers.
    match = re.search(pattern.replace("#", r"([0-9]{1,12})(?![0-9])"), sample[2], re.M)
    return tuple(map(int, match.groups())) if match else None


def elapsed(sample):
    return field(sample, DURATION)[0] / 1000


def continuous(a, b):
    return 0 < b[0] - a[0] <= 2 and 0 < elapsed(b) - elapsed(a) <= 2


def active_ranges(samples):
    """Split pauses, resumptions and cancelled strokes even without a release poll."""
    rows = []
    for sample in samples:
        gesture = field(sample, r"^最近一次实时连接 · 平板发起 # 次，提交 # 次，取消 # 次")
        progress = field(sample, PROGRESS)
        channel = field(sample, r"^手势通道 · 最长无有效回执 # 毫秒，恢复成功 #/# 次")
        recovering = channel and channel[1] != channel[2]
        active = (gesture and gesture[0] == gesture[1] + gesture[2] + 1
                  and progress and not recovering)
        key = gesture, channel[1:] if channel else None
        if rows and (not active or key != last_key or progress <= previous
                     or not continuous(rows[-1], sample)):
            if len(rows) >= 3:
                yield rows
            rows = []
        if active:
            rows.append(sample)
            last_key, previous = key, progress
    if len(rows) >= 3:
        yield rows


def select(samples, arg):
    lo, hi = map(float, arg.split(":"))
    if not 0 <= lo < hi < math.inf:
        raise ValueError
    first, last = [min(range(len(samples)), key=lambda i: abs(elapsed(samples[i]) - target))
                   for target in (lo, hi)]
    if max(abs(elapsed(samples[first]) - lo), abs(elapsed(samples[last]) - hi)) > 1:
        raise ValueError
    return samples[first:last + 1]


def delta(rows, pattern):
    counters = [field(s, pattern) for s in rows]
    if not all(counters):
        return None
    if any(any(j < i for i, j in zip(x, y)) for x, y in zip(counters, counters[1:])):
        return None
    return tuple(j - i for i, j in zip(counters[0], counters[-1]))


def changing_ranges(samples):
    """Keep at least two complete poll intervals from the same open stroke."""
    for rows in active_ranges(samples):
        first = 0
        for i in range(1, len(rows)):
            pair = rows[i-1:i+1]
            motion, sent = delta(pair, MOTION), delta(pair, SENT)
            if (motion and sent and motion[0] and sent[0]
                    and not any(motion[1:]) and not sent[1]):
                continue
            if i - first >= 3:
                yield rows[first:i]
            first = i
        if len(rows) - first >= 3:
            yield rows[first:]


def presentation(rows, span):
    # The first poll can still hold output timestamps from before the stroke.
    points = sorted({p for row in rows[1:] for p in row[3] if type(p) is int and 0 < p < 2**63-1})
    # Count only observed new presentations over the *whole* poll interval.
    # This preserves an initial/final stall even if the timestamp span is
    # too short to quote a representative first-to-last presentation rate.
    if points and span > 0:
        print(f"轮询区间记录到 {len(points)} 个去重呈现时间戳，按全部采样时间约 {len(points)/span:.2f} 帧/秒。"
              "含首尾空档，采样缺失也会降低此值。")
    if len(points) < 2 or abs((points[-1] - points[0])/1e9 - span) >= 1:
        print("时间戳覆盖不足，无法确认实际呈现。")
        return
    gaps = sorted((b-a)/1e6 for a, b in zip(points, points[1:]))
    duration = points[-1] - points[0]
    rate = len(gaps) * 1e9 / duration
    bounds = [bisect_left(points, points[0]+i*10**9) for i in range(1+duration//10**9)]
    print(f"图层呈现 {len(points)} 帧，首末跨度 {duration/1e9:.3f} s，{rate:.2f} 帧/秒。"
          f"间隔中位 {median(gaps):.1f}，P95 {gaps[math.ceil(.95*len(gaps))-1]:.1f}，"
          f"最长 {gaps[-1]:.1f} ms，超过 100 ms 共 {sum(t > 100 for t in gaps)} 次。")
    seconds = [b-a for a, b in zip(bounds, bounds[1:])]
    print("首帧起各完整秒帧数", seconds)
    if seconds:
        print(f"达到 90 帧共 {sum(n >= 90 for n in seconds)}/{len(seconds)} 秒。")


def sender(log, start, end):
    records = report._relay_records(log, start, end)
    pipeline = records["pipeline"]
    stages = {
        "pipeline": ("完整画面数", "送入编码器帧数", "编码器丢帧数", "最慢编码回调 ms",
                     "逐包发送耗时 ms", "发送字节（含封装）"),
        "capture": ("原始完整画面最大间隔 ms", "采集间隔 ≥50 ms 次数", "采集间隔 ≥250 ms 次数",
                    "编码中覆盖帧数", "其他覆盖帧数", "送编时距采集最长 ms"),
        "encode": ("送编最大间隔 ms", "送编间隔 ≥50 ms 次数", "送编间隔 ≥250 ms 次数",
                   "编码回调数", "送编至回调累计 ms", "帧率定时等待 ms"),
        "admission": ("等待发送窗口 ms", "发送占用 ms", "待发队列 ms", "等待尾包 ms",
                      "主动限速 ms", "反馈或恢复等待 ms"),
        "parallel": ("并行送编数", "送编深度峰值", "回调乱序数", "等待交接帧数",
                     "交接最长 ms", "交给发送端帧数"),
        "train": ("预测帧数", "大预测帧数", "大预测帧首发到数据发完 ≥33 ms 帧数",
                  "大预测帧数据发送最长 ms", "大预测帧最大字节数（含封装）", "使用扩展交错次数"),
        "burst": ("大预测帧计时样本数", "大预测帧数据发送累计微秒", "超过 64 片的大预测帧数",
                  "借用闲置时间提速次数", "预计节省发包微秒", "因 44 ms 截止时间提速次数"),
        "split": ("分段调度大预测帧数", "分段调度数据预计提前微秒", "分段调度发完数据累计微秒",
                  "分段调度发送字节（含封装）", "所有大预测帧编码负载字节", "所有预测帧编码负载字节"),
    }
    for kind, labels in stages.items():
        for label, values in zip(labels, zip(*records[kind])):
            print("Mac 各统计段" + label, list(values))
    flow = records["flow"]
    if flow:
        frames, peak, size, rtt, _, bitrate = zip(*flow)
        print("Mac 各统计段发送数", list(frames))
        print("Mac 各统计段编码目标 kbps", list(bitrate))
        if pipeline and len(pipeline) != len(flow):
            print("采集与发送统计段数不一致，无法逐段比较。")
        print(f"待确认峰值 {max(peak)} 帧、{max(size)} 字节，回执最长 {max(rtt)} ms，"
              f"目标 {min(bitrate)}–{max(bitrate)} kbps。")
    if records["delivery"]:
        print("Mac 各统计段发包目标 kbps", [row[2] for row in records["delivery"]])
    if records["recovery"]:
        print("Mac 各统计段关键帧请求次数", [row[0] for row in records["recovery"]])
    for line in report._relay(log, start, end):
        print(line)


def analyze(rows, log):
    if len(rows) < 3 or any(not continuous(x, y) for x, y in zip(rows, rows[1:])):
        print("采样不足或计时不连续。")
        return
    start, end = rows[0], rows[-1]
    dt = end[0] - start[0]
    print(f"\n连接 {elapsed(start):.3f}–{elapsed(end):.3f} s · 采样 {dt:.3f} s")
    progress = delta(rows, PROGRESS)
    if progress:
        print(f"进度回执 {progress[0]} 次，约 {progress[0]/dt:.1f} 次/秒。相同位置重复回执也会计入。")
    motion = delta(rows, MOTION)
    if motion:
        print(f"三指采样变化 {motion[0]} 次，边界未变 {motion[1]} 次，区间未变 {motion[2]} 次。")
    changes = delta(rows, SENT)
    if changes:
        print(f"三指发包进度变化 {changes[0]} 次，约 {changes[0]/dt:.1f} 次/秒，重复保活 {changes[1]} 次。")
    for pattern, label in ((r"^组帧 # 帧", "Pad 组帧"), (r"^提交显示 # 帧", "提交")):
        count = delta(rows, pattern)
        if count:
            print(f"{label} {count[0]} 帧，{count[0]/dt:.2f} 帧/秒。")
    presentation(rows, dt)
    sent = delta(rows, r"^连续帧 # 对，起发间隔合计 # ms，另有起发相隔至少 250 ms 共 # 对")
    if sent:
        mean = f"{sent[1]/sent[0]:.1f} ms" if sent[0] else "未知"
        print(f"Mac 起发间隔小于 250 ms 的 {sent[0]} 对，均值 {mean}，另有 {sent[2]} 对至少 250 ms。")
    slow = delta(rows, r"^连续帧交付间隔至少 50 ms 共 # 次，起发已达 # 次，首片才达 # 次，组帧交付才达 # 次")
    if slow:
        print(f"上述小于 250 ms 的相邻帧中，交付间隔达到 50 ms 共 {slow[0]} 次，"
              f"起发已达 {slow[1]}，首片才达 {slow[2]}，组帧才达 {slow[3]}。")
    traffic = delta(rows, r"^PAD_MESH direct=# relay=# other=#$")
    if traffic and any(traffic):
        rates = [f"{label}接收 {size} 字节，约 {size*8/dt/1000:.1f} kbps"
                 for label, size in zip(("直连", "中继", "其他"), traffic) if size]
        print("。".join(rates) + "。计数分批刷新，不能单独推算视频码率或链路可用带宽。")
    sender(log, start[0], end[0])
    for line in report._route(rows):
        print(line)
    for line in report._video(end[2], start[2]):
        if line.startswith(("组帧丢弃", "解码队列溢出", "预测帧恢复", "预测帧补片", "组帧超时",
                            "443 解码恢复", "443 解码突发", "443 组帧")):
            print(line)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--changing-only", action="store_true")
    parser.add_argument("folder", type=Path)
    parser.add_argument("ranges", nargs="*")
    args = parser.parse_args(argv)
    samples = [s for s in report._samples(args.folder) if field(s, DURATION)]
    if not samples:
        raise SystemExit("缺少有效采样。")
    try:
        windows = ([select(samples, arg) for arg in args.ranges] if args.ranges
                   else list(active_ranges(samples)))
    except ValueError:
        raise SystemExit("请检查起止时间，单位为连接开始后的秒数。") from None
    if args.changing_only:
        windows = [part for rows in windows for part in changing_ranges(rows)]
        if not windows:
            raise SystemExit("没有足够的变化采样，或此版本缺少进度和保活计数。")
        print("仅保留各轮询区间均有变化采样和发包，且无位置不变采样及重复保活的片段。不能据此证明每一刻都有移动。")
    if not windows:
        raise SystemExit("没有连续 3 次采样跨越的单次三指操作。可显式传入起止时间。")
    log = report._lines(args.folder/"phases.log")
    print("Pad 按首末采样差统计，呈现按去重后的首末帧计算。Mac 逐段统计按收到时间选取，首尾可能跨越手势边界。")
    for rows in windows:
        analyze(rows, log)


if __name__ == "__main__":
    main()
