"""Offline report for one Pad run. Never echo log text or device identifiers."""
import json
import math
from bisect import bisect_left
from collections import Counter
from pathlib import Path
import re
from statistics import median

# Use the same allowlist for live capture and offline reading. Only bounded
# unsigned ASCII decimals belong in Mac relay counters.
_RELAY_KINDS = ("flow", "recovery", "window", "pipeline", "source", "display", "capture", "intake",
                "encode", "parallel", "admission", "delivery", "repair", "large", "train", "burst", "split")
RELAY_RECORD = "(" + "|".join(_RELAY_KINDS) + r")((?: [0-9]{1,12}){6})"
_STAMP = r"[0-9]{1,12}(?:\.[0-9]{1,9})?"
_BYTES = r"(0|[1-9][0-9]{0,11})"
_PAD_MESH = re.compile(rf"^PAD_MESH direct={_BYTES} relay={_BYTES} other={_BYTES}$", re.M)
_PAD_UDP = re.compile(rf"^PAD_UDP udp={_BYTES} tcp={_BYTES} fast=([01])$", re.M)
_MAC_UDP = re.compile(rf"({_STAMP}) TL_PHASE mac-udp {_BYTES} {_BYTES} ([01])")


def _lines(path):
    try:
        return path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []


def _samples(folder):
    for line in _lines(folder / "samples.jsonl"):
        try:
            row = json.loads(line)
            begin, end = float(row["begin"]), float(row["end"])
        except (ValueError, TypeError, KeyError, OverflowError, RecursionError):
            continue
        if not 0 <= begin <= end < math.inf or not isinstance(row.get("counts"), str):
            continue
        if "持续时间" not in row["counts"]:
            continue
        pts = row.get("present")
        yield begin, end, row["counts"], pts if isinstance(pts, list) else []


def _pad_route(counts):
    """PAD_MESH and PAD_UDP share a snapshot. The split is part of relay."""
    totals, split = _PAD_MESH.findall(counts), _PAD_UDP.findall(counts)
    if len(totals) != 1:
        return None, None
    totals = tuple(map(int, totals[0]))
    if len(split) == 1:
        udp, tcp, fast = map(int, split[0])
        if udp + tcp == totals[1]:
            return totals, (udp, tcp, fast)
    return totals, None


def _mac_routes(log):
    # These records are cumulative, unlike the per-period RELAY_RECORDs.
    for line in log:
        match = _MAC_UDP.fullmatch(line)
        if match:
            yield float(match[1]), int(match[2]), int(match[3]), int(match[4])


def _relay_split(device, rows):
    # Keep each receiver's own boundaries. Mac phase samples need not align
    # with Pad polls. The fast flag describes sending, never received traffic.
    if not rows:
        return
    if len(rows) < 2:
        yield f"{device} 中继分项只有一次采样，无法计算增量。"
        return
    if any(b[0] <= a[0] or b[1] < a[1] or b[2] < a[2] for a, b in zip(rows, rows[1:])):
        yield f"{device} 中继分项计数或时间重置，无法计算增量。"
        return
    start, end = rows[0], rows[-1]
    udp, tcp = end[1] - start[1], end[2] - start[2]
    fast = sum(r[3] for r in rows)
    yield (f"{device} 中继收包增量（窗口内首末采样相隔 {end[0]-start[0]:.2f} 秒），"
           f"UDP {udp} 字节，TCP {tcp} 字节。{device} 发送策略采样中，快速档 {fast}/{len(rows)} 次。")
    # Receiving a control duplicate is enough to increment both counters.
    # Snapshot differences cannot identify the transport of an individual frame.
    intervals = list(zip(rows, rows[1:]))
    mixed = sum(a[1] < b[1] and a[2] < b[2] for a,b in intervals)
    changes = sum(a[3] != b[3] for a,b in intervals)
    yield (f"{device} 相邻采样共 {len(intervals)} 段，UDP 与 TCP 同时增量 {mixed} 段，"
           f"发送档位不同 {changes} 段。均不能据此认定某帧的线路。")


def _video_pauses(log):
    """Only pair explicit events on the Mac clock, never infer UI warning counts."""
    paused = None
    durations = []
    last = -1
    for line in log:
        m = re.fullmatch(rf"({_STAMP}) TL_PHASE (video-paused|video-resumed)", line)
        if not m:
            continue
        stamp = float(m[1])
        if stamp < last or (m[2] == "video-paused") != (paused is None):
            yield "Mac 视频暂停和恢复记录不配对，未计算时长。"
            return
        last = stamp
        if paused is None:
            paused = stamp
        else:
            durations.append(stamp - paused)
            paused = None
    if durations:
        yield (f"Mac 记录到视频暂停后恢复 {len(durations)} 次，合计 {sum(durations):.2f} 秒，"
               f"最长 {max(durations):.2f} 秒。只计配对事件，不代表 Pad 提示次数或定格时长。")
    if paused is not None:
        yield "Mac 最后一次视频暂停未记录到恢复，未计入时长。"


def _route(samples):
    """Only classify changes between validated snapshots, never handshake bytes."""
    routes = [_pad_route(row[2]) for row in samples]
    if len(routes) < 2 or not routes[0][0] or not routes[-1][0]:
        return
    counters = [total for total, _ in routes if total]
    if any(y < x for a,b in zip(counters,counters[1:]) for x,y in zip(a,b)):
        yield "线路计数已重置，无法比较。"
        return
    direct, relay, other = [y-x for x,y in zip(counters[0],counters[-1])]
    if direct+relay+other:
        yield f"窗口内 Pad 收包增量，直连 {direct} 字节，中继 {relay} 字节，其他 {other} 字节。"
    if all(split for _, split in routes):
        yield from _relay_split("Pad", [(sample[0], *split) for sample, (_, split) in zip(samples, routes)])
    elif any(split for _, split in routes):
        yield "Pad 中继分项缺失或与总数不符，未计算分项增量。"


def _video(last, first=None):
    # Use only cumulative counters. For a motion window, subtract the *same*
    # two Pad polls used for fps. Missing fields on older builds are unknown.
    # Validate the session peak in both polls but never subtract it.
    peak = "#" if first is None else r"[0-9]{1,12}"
    peak_label = "，全程最长 {} ms。" if first is None else "。"
    overflow = "，溢出时最多 {} 字节，跨度最长 {} 微秒" if first is None else ""
    fields = (
        (r"^关键帧补片请求 # 次，共 # 片。", "关键帧补片请求 {} 次，共 {} 片。"),
        (r"^预测帧补片请求 # 次，其中整帧 # 次，请求后补齐 # 帧。",
         "预测帧补片请求 {} 次，其中整帧 {} 次，请求后补齐 {} 帧（含自然到达和纠错）。"),
        (r"^预测帧恢复 · 依赖失效 # 帧，补片超时 # 次，跨组补片 # 次。",
         "预测帧恢复中依赖失效 {} 帧，补片超时 {} 次，跨组补片 {} 次。"),
        (r"^组帧 [0-9]+ 帧，丢弃 # 帧，恢复 [0-9]+ 片，请求关键帧 # 次，其中静止补帧实际发送 # 次",
         "组帧丢弃 {} 帧，关键帧请求 {} 次，其中静止补帧 {} 次。"),
        (r"解码队列溢出 # 次", "解码队列溢出 {} 次。"),
        (r"^443 解码 · 第七帧起接收 # 帧", "紧凑连续帧中，第七帧起额外保留 {} 帧。"),
        (r"^443 解码恢复 · 短时衔接 # 帧，等待超限 # 次，容量超限 # 次。$",
         "443 解码恢复 · 短时衔接 {} 帧，等待超限 {} 次，容量超限 {} 次。"),
        (rf"^443 解码突发 · 扩容接收 # 帧，溢出时最多 {peak} 字节，跨度最长 {peak} 微秒，近期有输出 # 次，无输出 # 次。$",
         "443 解码突发 · 扩容接收 {} 帧" + overflow + "，溢出时近期有输出 {} 次，无输出 {} 次。"),
        (r"^443 组帧 · 大预测帧 # 帧，交付才达 50 ms 共 # 次，首片至交付至少 33 ms 共 # 次，最长 " + peak + r" ms。$",
         "443 组帧 · 大预测帧 {} 帧，交付间隔到组帧时才达 50 ms 共 {} 次，首片至交付至少 33 ms 共 {} 次" + peak_label),
        (r"^443 送显 · 相邻帧分开预约 # 次", "相邻帧分开预约 {} 次。"),
        (r"^443 时序 · 上帧尚未到期 # 次，间隔不足一次刷新 # 次，积压追赶 # 次。",
         "443 时序 · 上帧尚未到期 {} 次，间隔不足一次刷新 {} 次，积压追赶 {} 次。"),
        (r"^443 恢复 · 同一进度重复请求 # 次，延时补齐预测帧 # 帧，关键帧 # 帧。",
         "同一进度重复请求 {} 次，延时补齐预测帧 {} 帧、关键帧 {} 帧。"),
        (r"^组帧超时 · 缺前序 # 次，预测帧 # 次，关键帧 # 次。窗口挤出 # 次",
         "组帧超时涉及缺前序 {} 次、预测帧 {} 次、关键帧 {} 次，窗口挤出 {} 次。"),
        (r"^连续帧交付间隔至少 50 ms 共 # 次，起发已达 # 次，首片才达 # 次，组帧交付才达 # 次",
         "连续帧交付间隔达到 50 ms 共 {} 次。最早在起发时达到 {} 次、首片抵达时达到 {} 次、组帧交付时达到 {} 次。"),
    )
    for pattern, fmt in fields:
        field = re.compile(pattern.replace("#", r"([0-9]{1,12})"), re.MULTILINE)
        end = field.search(last)
        if not end:
            continue
        values = list(map(int, end.groups()))
        if first is not None:
            start = field.search(first)
            if not start:
                continue
            values = [v - int(base) for v, base in zip(values, start.groups())]
            if min(values) < 0:
                yield "部分视频计数重置，未计算该组差值。"
                continue
        yield fmt.format(*values)


def _relay_records(log, begin, end):
    # Per-period deltas, stamped when read on the Mac. Bucket the same way
    # as the original Pad baseline. IDR waits are included in blocked time.
    records = {kind: [] for kind in _RELAY_KINDS}
    for line in log:
        match = re.fullmatch(rf"({_STAMP}) TL_PHASE " + RELAY_RECORD, line)
        if match and begin < float(match[1]) <= end:
            records[match[2]].append(tuple(map(int, match[3].split())))
    return records


def _edge(log, begin, end):
    data = [tuple(map(int, line.split()[3:])) for line in log
            if re.fullmatch(_STAMP + r" TL_PHASE udp-edge(?: [0-9]{1,12}){12}", line)
            and begin < float(line.split()[0]) <= end]
    if data:
        hg, hl, pg, pl, hb, pb, drops, asks, hits, sent, priority, peak = zip(*data)
        yield (f"北京中继入口序号缺口和迟到包，Mac {sum(hg)}/{sum(hl)}，Pad {sum(pg)}/{sum(pl)}。"
               f"限流 Mac {sum(hb)} 包、Pad {sum(pb)} 包，内核报告丢弃 {sum(drops)} 包，"
               f"批处理最长 {max(peak)} 微秒，优先转发 {sum(priority)} 包。")
        yield (f"Pad 请求补齐 {sum(asks)} 个外层序号，中继缓存命中 {sum(hits)} 片，"
               f"发出 {sum(sent)} 片。序号缺口可能含乱序，发出不代表及时组帧。")


def _relay(log, begin, end):
    yield from _edge(log, begin, end)
    yield from _relay_split("Mac", [row for row in _mac_routes(log) if begin <= row[0] <= end])
    records = _relay_records(log, begin, end)
    flow = records["flow"]
    if flow:
        yield (f"Mac 发送受限约 {sum(row[4] for row in flow)} ms"
               f"（按窗口内收到的 {len(flow)} 段统计）。")
    pipeline = records["pipeline"]
    if pipeline:
        # Frame counts are independent stage deltas. In-flight work can cross
        # sample boundaries. Only the encoder's explicit drop count is a loss.
        captured, submitted, dropped, callback_ms, send_ms, wire_bytes = zip(*pipeline)
        yield (f"Mac 采集与编码统计共 {len(pipeline)} 段。采集完整画面 {sum(captured)} 帧，"
               f"送入编码器 {sum(submitted)} 帧，编码器丢弃 {sum(dropped)} 帧，"
               f"编码回调最长 {max(callback_ms)} ms，逐包发送累计 {sum(send_ms)} ms，"
               f"含封装共发送 {sum(wire_bytes)} 字节。")
    if records["large"]:
        yield _large(records["large"])
    if records["train"]:
        yield _train(records["train"])
    if records["burst"]:
        yield _burst(records["burst"])
    if records["split"]:
        yield _split(records["split"])
    if records["source"]:
        raw, replaced, idle, wait, gap, pts = zip(*records["source"])
        yield (f"Mac 屏幕回调收到 {sum(raw)} 帧，交接前替换 {sum(replaced)} 帧，空闲通知 {sum(idle)} 次，"
               f"交接最长 {max(wait)} ms，回调最长间隔 {max(gap)} ms，画面时间戳最长间隔 {max(pts)} ms。")
    if records["intake"]:
        yield _intake(records["intake"])
    if records["display"]:
        changed, held, flushed, expired, ticks, gap = zip(*records["display"])
        yield (f"Mac 横滑进度变化 {sum(changed)} 次，暂存 {sum(held)} 次，随刷新提交 {sum(flushed)} 次，"
               f"过期或失效 {sum(expired)} 次。刷新回调 {sum(ticks)} 次，最长间隔 {max(gap)} ms。"
               "刷新回调不代表桌面内容变化或平板实显。")
    if records["capture"]:
        gap, slow, long_gap, vt, other, age = zip(*records["capture"])
        label = "编码队列收到完整画面" if records["source"] else "原始完整画面回调"
        yield (f"Mac {label}间隔最长 {max(gap)} ms，≥50 ms 共 {sum(slow)} 次，"
               f"其中 ≥250 ms 共 {sum(long_gap)} 次。静止画面也可能产生长间隔。"
               f"编码进行中覆盖待送画面 {sum(vt)} 帧，其他时段覆盖 {sum(other)} 帧，"
               f"最新画面送编时距采集最长 {max(age)} ms。")
    if records["encode"]:
        gap, slow, long_gap, callbacks, elapsed, cadence = zip(*records["encode"])
        yield (f"Mac 送编间隔最长 {max(gap)} ms，≥50 ms 共 {sum(slow)} 次，"
               f"其中 ≥250 ms 共 {sum(long_gap)} 次。编码回调 {sum(callbacks)} 次，"
               f"送编至回调累计 {sum(elapsed)} ms，帧率定时等待累计 {sum(cadence)} ms。")
    if records["parallel"]:
        second, depth, reordered, held, wait_ms, outputs = zip(*records["parallel"])
        yield (f"Mac 并行送编 {sum(second)} 次，峰值 {max(depth)} 帧，回调乱序 {sum(reordered)} 次，"
               f"交接等待 {sum(held)} 帧，回调到交接最长 {max(wait_ms)} ms，交给发送端 {sum(outputs)} 帧。")
    if records["admission"]:
        window, writer, queued, tail, paced, feedback = map(sum, zip(*records["admission"]))
        yield (f"Mac 送编前等待发送窗口 {window} ms，发送占用 {writer} ms，待发队列 {queued} ms，"
               f"等待尾包 {tail} ms，主动限速 {paced} ms，反馈或恢复 {feedback} ms。"
               "按每次推迟到下次检查的实测间隔分类，含调度延迟，与已有发送统计重叠。")
    if records["delivery"]:
        samples, peak, pace, repairs, overrides, size = zip(*records["delivery"])
        delay = f"相对排队延迟峰值 {max(peak)} ms" if sum(samples) else "未观测到排队延迟样本"
        yield (f"Mac 收到 {sum(samples)} 条送达反馈，{delay}。发包目标采样 {min(pace)}–{max(pace)} kbps，"
               f"实际补发 {sum(repairs)} 片，关键帧因组帧时限提速 {sum(overrides)} 次，最长关键帧 {max(size)} 字节（含封装）。")
    if records["repair"]:
        unsent, duplicates, reserved, wait, requests, packets = zip(*records["repair"])
        yield (f"Mac 关键帧补片跳过未首发 {sum(unsent)} 片、排队中重复 {sum(duplicates)} 片，"
               f"预留 {sum(reserved)} 片，最长排队 {max(wait)} ms。"
               f"预测帧接受补片请求 {sum(requests)} 次，实际补发 {sum(packets)} 片。")
    recovery = records["recovery"]
    if recovery:
        feedback, reencode, sent, failed, waiting, paced = map(sum, zip(*recovery))
        yield (f"Mac 恢复统计共 {len(recovery)} 段。收到关键帧请求反馈 {feedback} 次，"
               f"请求重编码 {reencode} 次，成功发出关键帧 {sent} 帧，发送失败 {failed} 帧。"
               f"等待关键帧确认约 {waiting} ms，已计入发送受限。主动限速约 {paced} ms，单独统计。")
    windows = records["window"]
    if windows:
        # Limits are gauges. The other four fields are per-period deltas.
        # Key, byte and frame waits are disjoint components of flow.blockedMS,
        # each rounded at the sender. Never add them to that total again.
        final = windows[-1][0]
        peak = max(row[1] for row in windows)
        extra, acks, frames_ms, bytes_ms = map(sum, zip(*(row[2:] for row in windows)))
        yield (f"Mac 发送窗口统计共 {len(windows)} 段。末段结束时待确认帧数上限为 {final} 帧，"
               f"采样期间最高上限为 {peak} 帧。使用额外额度发送 {extra} 帧，收到有效组帧回执 {acks} 次。"
               f"达到帧数上限受限约 {frames_ms} ms，达到字节上限受限约 {bytes_ms} ms，均计入发送受限。")


def _intake(records):
    notify, idle, pts, misses, tries, success = zip(*records)
    return (f"Mac 采集通知最长间隔 {max(notify)} ms，完整画面回调间隔 ≥50 ms 且有空闲通知 {sum(idle)} 次，"
            f"时间戳间隔 ≥50 ms 共 {sum(pts)} 次。第二帧初次未放行 {sum(misses)} 次，"
            f"定时复查 {sum(tries)} 次，复查后并行送编 {sum(success)} 帧。")


def _large(records):
    sent, ack, early, retry, peak, delay = zip(*records)
    return (f"Mac 大关键帧发出 {sum(sent)} 次，确认 {sum(ack)} 次，已丢弃后提前恢复 {sum(early)} 次，"
            f"等到重试时限 {sum(retry)} 次，最大 {max(peak)} 字节，已结束等待最长 {max(delay)} ms。")


def _train(records):
    total, large, slow, duration, size, extended = zip(*records)
    return (f"Mac 预测帧 {sum(total)} 帧，其中大预测帧 {sum(large)} 帧。"
            f"大预测帧从首发到数据发完至少 33 ms 共 {sum(slow)} 帧，最长 {max(duration)} ms，"
            f"含封装最大 {max(size)} 字节。使用扩展交错 {sum(extended)} 次。")


def _burst(records):
    count, elapsed_us, over64, boosted, saved_us, deadline = map(sum, zip(*records))
    average = f"平均数据发送耗时 {elapsed_us / count / 1000:.2f} ms" if count else "未计算平均耗时"
    return (f"Mac 大预测帧计时 {count} 帧，{average}，其中超过 64 片 {over64} 帧。"
            f"借用闲置时间提速 {boosted} 次，预计累计节省发包时间 {saved_us / 1000:.3f} ms。"
            f"因 44 ms 截止时间提速 {deadline} 次。")


def _split(records):
    count, lead_us, elapsed_us, wire_bytes, large_bytes, total_bytes = map(sum, zip(*records))
    # The timing and wire totals concern only split frames. The two payload
    # counters cover all predictions, even when none used split scheduling.
    timing = (f"从首发到发完数据平均 {elapsed_us / count / 1000:.2f} ms，含封装共 {wire_bytes} 字节。"
              f"数据预计累计提前 {lead_us / 1000:.3f} ms 发完，不代表整帧发送提速。"
              if count else "未计算平均耗时。")
    return (f"Mac 分段调度大预测帧 {count} 帧，{timing}"
            f"所有预测帧编码负载 {total_bytes} 字节，其中大预测帧 {large_bytes} 字节。")


def _motion(folder, samples, log):
    bar = _lines(folder / "motion.log")
    if not bar or not bar[0].startswith("draw ") or not bar[-1].startswith("end "):
        return ["运动条缺少完整起止记录，未计算帧率。"]
    try:
        start, stop = (float(row.split()[1]) for row in (bar[0], bar[-1]))
    except (IndexError, ValueError):
        return ["运动条时间无效，未计算帧率。"]
    # Match the v0.1.24 baseline. Only the poll boundaries use the Mac clock.
    window = [s for s in samples if s[0] >= start + 2.8 and s[1] <= stop - 2.5]
    if not 40 <= stop - start <= 45 or len(window) < 3:
        return ["运动条或采样不完整，未计算帧率。"]
    span = window[-1][0] - window[0][0]
    if span < 30 or any(b[0] <= a[0] or b[0] - a[0] > 2 for a, b in zip(window, window[1:])):
        return ["运动采样中断或覆盖不足，未计算帧率。"]
    durations = [int(m[1]) for s in window if (m := re.search(r"持续时间 ([0-9]{1,12}) 毫秒", s[2]))]
    if durations != sorted(durations):
        return ["运动期间连接计时重置，未计算帧率。"]
    rates = []
    for field in ("组帧", "提交显示"):
        matches = [re.search(field + r" ([0-9]{1,12})\b", s[2]) for s in window]
        counts = [int(m[1]) for m in matches if m]
        if counts != sorted(counts):
            return ["运动期间计数重置，未计算帧率。"]
        if matches[0] and matches[-1]:
            rates.append(f"{field} {(counts[-1] - counts[0])/span:.2f} 帧/秒")
    result = [f"运动采样 {span:.2f} 秒，" + ("，".join(rates) or "缺少组帧与提交计数") + "。"]
    modes = {m[1] for s in window if (m := re.search(r"显示选项 · (匀速|标准|刷新对齐)，", s[2]))}
    if modes:
        result.append("采样中观测到的显示模式为" + "、".join(sorted(modes)) + "。"
                      + ("本段混用多个模式，无法用于单一模式对照。" if len(modes) > 1 else ""))
    else:
        result.append("显示模式未知。")
    for label, message in ((r"平板发起", "窗口内新发起三指手势 {} 次。"),
                           (r"超时遮蔽", "窗口内视频超时遮蔽 {} 次。")):
        poll = [re.search(label + r" ([0-9]{1,12}) 次", s[2]) for s in window]
        deltas = [int(match[1]) for match in poll if match]
        if poll[0] and poll[-1] and deltas == sorted(deltas):
            result.append(message.format(deltas[-1] - deltas[0]))
    result.extend(_video(window[-1][2], window[0][2]))
    result.extend(_route(window))
    result.extend(_relay(log, window[0][0], window[-1][0]))
    # Exclude the first poll's buffered frames. Android timestamps are ns.
    points = sorted({p for s in window[1:] for p in s[3] if type(p) is int and 0 < p < 2**63-1})
    if len(points) < 2 or abs((points[-1] - points[0])/1e9 - span) > 2:
        return result + ["视频图层时间戳不足或覆盖不全，无法确认实际呈现帧率。"]
    gaps = sorted((b - a)/1e6 for a, b in zip(points, points[1:]))
    fps = len(gaps) * 1e9 / (points[-1] - points[0])
    p95 = gaps[math.ceil(.95 * len(gaps)) - 1]
    result.append(f"视频图层呈现 {fps:.2f} 帧/秒，间隔中位数 {median(gaps):.1f} ms，"
                  f"P95 {p95:.1f} ms，最长 {gaps[-1]:.1f} ms，超过 100 ms 共 {sum(g > 100 for g in gaps)} 次。")
    # Include seconds with no presentations, exclude only the final partial second.
    edges = [bisect_left(points, t) for t in range(points[0], points[-1] + 1, 10**9)]
    per_second = sorted(b-a for a, b in zip(edges, edges[1:]))
    if per_second:
        result.append(f"首帧起 {len(per_second)} 个完整秒，实显帧数 P5 {per_second[math.ceil(.05*len(per_second))-1]}，"
                      f"中位数 {median(per_second):g}，达到 60 帧共 {sum(n >= 60 for n in per_second)} 秒，"
                      f"达到 90 帧共 {sum(n >= 90 for n in per_second)} 秒，"
                      f"超过 1 秒的呈现间隔 {sum(g > 1000 for g in gaps)} 次。")
    return result


def _gestures(counts):
    # Capture only explicit numeric fields. Never interpolate a raw reason or line.
    totals, split = _pad_route(counts)
    if totals:
        yield "接收字节数，直连 {}，中继 {}，其他 {}。".format(*totals)
    if split:
        yield f"其中 Pad 中继收包累计 UDP {split[0]} 字节，TCP {split[1]} 字节。"
    held = re.search(r"^三指保活 · 主动补发 ([0-9]{1,12}) 次，按住时超时 ([0-9]{1,12}) 次，"
                     r"最近超时输入回执年龄 ([0-9]{1,12}) 毫秒，手势回执年龄 ([0-9]{1,12}) 毫秒，"
                     r"发送最长间隔 ([0-9]{1,12}) 毫秒。$", counts, re.M)
    if held:
        retries, timeouts, age, reply, gap = map(int, held.groups())
        yield f"三指保活主动补发 {retries} 次，按住时超时 {timeouts} 次。"
        if timeouts:
            yield (f"最近一次中断时，距上次有效输入回执 {age} ms，距手势回执 {reply} ms，"
                   f"发送最长间隔 {gap} ms。")
    fields = (
        (r"(?m)^PAD_WIFI held=([01])$", "Pad 末次 Wi-Fi 低延迟锁持有状态 {}（1 为已持有）。"),
        (r"(?m)^三指采样 · 进度变化 ([0-9]{1,12}) 次，边界未变 ([0-9]{1,12}) 次，区间未变 ([0-9]{1,12}) 次。$",
         "三指采样变化 {} 次，边界未变 {} 次，区间未变 {} 次。"),
        (r"(?m)^三指发送 · 进度变化 ([0-9]{1,12}) 次，重复保活 ([0-9]{1,12}) 次。$",
         "三指发包进度变化 {} 次，重复保活 {} 次。"),
        (r"持续时间 ([0-9]+) 毫秒", "最近采样时连接已持续 {} ms。"),
        (r"最近一次实时连接 · 平板发起 ([0-9]+) 次，提交 ([0-9]+) 次，取消 ([0-9]+) 次",
         "Pad 三指合计发起 {} 次，提交 {} 次，取消 {} 次。"),
        (r"正常心跳回执 ([0-9]+) 次，往返中位数 ([0-9]+) 毫秒，P95 ([0-9]+) 毫秒",
         "心跳往返 {} 次，中位数 {} ms，P95 {} ms。"),
        (r"手势通道 · 最长无有效回执 ([0-9]+) 毫秒，恢复成功 ([0-9]+)/([0-9]+) 次",
         "手势通道最长无回执 {} ms，恢复成功 {}/{} 次。"),
        (r"公网终点回执 · 停发后收到 ([0-9]+) 次，超时 ([0-9]+) 次，首发至回执最长 ([0-9]+) 毫秒",
         "公网终点停发后收到 {} 次，超时 {} 次，最长 {} ms。"),
        (r"公网迟到回执 · 保留原有效期，心跳 ([0-9]+) 次，进度 ([0-9]+) 次",
         "迟到回执未改变原有效期，心跳 {} 次，进度 {} 次。"),
        (r"公网三指终点 · 超过 450 毫秒后确认 ([0-9]+) 次", "首发 450 毫秒后确认的三指终点 {} 次。"),
        (r"三指结果查询 · 发起 ([0-9]+) 次，完成 ([0-9]+) 次，中止 ([0-9]+) 次，未确认 ([0-9]+) 次。",
         "三指结果查询 {} 次，完成 {} 次，中止 {} 次，未确认 {} 次。"),
        (r"(?m)^PAD_PROBE sent=([0-9]+) sendMaxMs=([0-9]+) writeMaxMs=([0-9]+) errors=([0-9]+) echoes=([0-9]+) echoMaxMs=([0-9]+)$",
         "Pad 探针发起 {} 次，最大发送间隔 {} ms，最长写入 {} ms，写入失败 {} 次，收到回包 {} 次，最大回包间隔 {} ms。"),
        (r"公网单指移动 · 停发 ([0-9]+) 次，新心跳确认 ([0-9]+) 次。", "公网单指移动停发 {} 次，新心跳确认 {} 次。"),
        (r"三指提交 · 收到 ([0-9]+) 次，入队 ([0-9]+) 次，终点首发 ([0-9]+) 次，完成 ([0-9]+) 次，中止 ([0-9]+) 次，已发未确认 ([0-9]+) 次。",
         "三指提交 · 收到 {} 次，入队 {} 次，终点首发 {} 次，完成 {} 次，中止 {} 次，已发未确认 {} 次。"),
        (r"三指未发送 · 输入暂停 ([0-9]+) 次，无匹配 ([0-9]+) 次，参数无效 ([0-9]+) 次，排队过期 ([0-9]+) 次，前序迟到 ([0-9]+) 次，恢复清队 ([0-9]+) 次，模式变更 ([0-9]+) 次，关闭 ([0-9]+) 次，进度中止 ([0-9]+) 次。",
         "三指未发送 · 输入暂停 {} 次，无匹配 {} 次，参数无效 {} 次，排队过期 {} 次，前序迟到 {} 次，恢复清队 {} 次，模式变更 {} 次，关闭 {} 次，进度中止 {} 次。"),
        (r"三指进度回执 ([0-9]+) 次，往返中位数 ([0-9]+) ms，P95 ([0-9]+) ms，最长 ([0-9]+) ms",
         "三指进度回执 {} 次，往返中位数 {} ms，P95 {} ms，最长 {} ms。"),
        (r"画面状态回执 · 最长间隔 ([0-9]+) 毫秒，超时遮蔽 ([0-9]+) 次",
         "画面回执最长间隔 {} ms，超时遮蔽 {} 次。"),
    )
    for pattern, fmt in fields:
        match = re.search(pattern, counts)
        if match:
            yield fmt.format(*match.groups())
    for mode in ("实测", "预演"):
        match = re.search(mode + r" · (?:尚无进度回执|进度回执 ([0-9]+) 次，往返中位数 "
                          r"([0-9]+) ms，P95 ([0-9]+) ms，最长 ([0-9]+) ms)。Mac 回复完成 "
                          r"([0-9]+) 次，取消 ([0-9]+) 次，中止 ([0-9]+) 次", counts)
        if match:
            progress = (f"进度回执 {match[1]} 次，往返中位数 {match[2]} ms，P95 {match[3]} ms，"
                        f"最长 {match[4]} ms" if match[1] else "尚无进度回执")
            yield (f"{mode}三指手势，Mac 回复完成 {match[5]} 次，取消 {match[6]} 次，"
                   f"中止 {match[7]} 次。{progress}。")


def summarize(folder: Path) -> str:
    """Summarize only observed measurements, even after a cancelled run."""
    log = _lines(folder / "phases.log")
    phases = Counter(line.split()[-1] for line in log
                     if re.fullmatch(rf"{_STAMP} TL_PHASE [a-z-]+", line))
    lines = ["Mac 本轮曾开启实测。" if "live-on" in phases else "未记录到 Mac 开启实测。"]
    if "enrollment-issued" in phases and "requested" not in phases:
        # Preflight and HTTP protocol switching alone do not prove enrollment.
        timings = {}
        for line in log:
            hit = re.fullmatch(rf"({_STAMP}) TL_PHASE (enrollment-issued|registered|wan-request-control|wan-upgrade-control)", line)
            if hit and (hit[2] == "enrollment-issued" or "enrollment-issued" in timings):
                timings.setdefault(hit[2], float(hit[1]))
        for phase, label in (("registered", "Mac 注册"), ("wan-request-control", "公网控制请求"),
                             ("wan-upgrade-control", "公网控制协议升级")):
            if phase in timings and timings[phase] >= timings["enrollment-issued"]:
                lines.append(f"{label}发生在签发后 {timings[phase]-timings['enrollment-issued']:.1f} 秒。")
        lines.append("尚未收到 Pad 的配对请求，无法确认双方已完成组网。")
    if "requested" in phases and "approved" not in phases:
        lines.append("Pad 请求已到达 Mac，本轮未完成授权。")
        if "grant-confirm" in phases:
            lines.append("Mac 已提交授权选择。")
        if "grant-scope-changed" in phases:
            lines.append("授权时显示器配置发生变化。")
        if "share-permission" in phases or "live-permission" in phases:
            lines.append("Mac 权限检查未通过。")
    if "session-target" in phases:
        for phase, label in (("session-target", "目标画面"), ("session-rendered", "渲染回执"),
                             ("session-ready", "操作状态确认"), ("session-swipe-started", "开始观察三指切换"),
                             ("session-swipe-ok", "确认仅目标屏切换"),
                             ("session-swipe-up", "提交三指上滑"), ("session-swipe-down", "提交三指下滑"),
                             ("session-swipe-disabled", "停用三指切换")):
            lines.append(f"Mac 记录到{label} {phases[phase]} 次。")
        lines.append(f"Mac 记录到启动采集 {phases['capture-started']} 次，"
                     f"暂停视频 {phases['video-paused']} 次，拒绝编辑 {phases['session-rejected']} 次。")
    if "session-control-held" in phases or "session-control-restored" in phases:
        lines.append(f"Mac 记录到暂停输入 {phases['session-control-held']} 次，"
                     f"沿用原画面恢复控制 {phases['session-control-restored']} 次。")
    if "first-frame-ack" not in phases:
        lines.append("缺少本轮首帧确认。")
    for event, description in (
        ("close-timeout", "Mac 记录到连接超时。" if "approved" in phases or "first-frame-ack" in phases
                          else "Mac 记录到配对或注册超时。"),
        ("close-peer-bye", "对端已结束连接。"),
        ("close-helper", "组网助手停止。"), ("close-local", "Mac 本机已结束联调。"),
        ("close-lock", "Mac 锁屏或会话不再活跃。"), ("video-paused", "Mac 记录到视频暂停。"),
    ):
        if event in phases:
            lines.append(description)
    lines.extend(_video_pauses(log))
    samples = list(_samples(folder))
    if "stun-unavailable" in phases:
        lines.append("未获得允许范围内的 STUN 地址，保留本地直连与中继。")
    for source,match in [
        ("Mac", next((m for line in log if (m := re.fullmatch(
            r"[0-9]+(?:\.[0-9]+)? TL_PHASE mac-discovery ([01]) ([01])", line))), None)),
        ("Pad", next((m for row in samples if (m := re.search(
            r"^PAD_DISCOVERY stun=([01]) public=([01])$", row[2], re.M))), None)),
    ]:
        if match:
            configured, candidate = ("有" if v=="1" else "无" for v in match.groups())
            lines.append(f"{source} 握手时，STUN 配置{configured}，公网 IPv4 候选{candidate}。")
    session_rows = (row for sample in reversed(samples) for row in sample[2].splitlines())
    for row in session_rows:
        hit = re.fullmatch(rf"PAD_SESSION frame={_BYTES} control={_BYTES} focus={_BYTES} "
                           rf"edited={_BYTES} rejected={_BYTES} ime={_BYTES} imeMaxMs={_BYTES}"
                           rf"(?: inputPauses={_BYTES} autoResume={_BYTES} earlyTarget={_BYTES}"
                           rf"(?: quietResumes={_BYTES})?)?", row)
        if hit:
            frames, controls, grants, edits, rejected, ime, latency, holds, resumes, early, quiet = hit.groups()
            lines.append(f"Pad 确认目标首帧 {frames} 次，完成放行 {controls} 次，编辑焦点 {grants} 次，"
                         f"输入法显示 {ime} 次，最慢 {latency} ms，编辑确认 {edits} 次，拒绝 {rejected} 次。")
            if holds is not None:
                lines.append(f"Pad 暂停输入 {holds} 次，自动请求新画面 {resumes} 次，"
                             f"提前收到新画面通知并跳过恢复请求 {early} 次。")
            if quiet is not None:
                lines.append(f"Pad 空闲时未弹出暂停提示即恢复 {quiet} 次。")
            break
    for sample in reversed(samples):
        keyboard = re.search(rf"^PAD_KEYBOARD keyboardRequests={_BYTES} manualIme={_BYTES}$", sample[2], re.M)
        if keyboard:
            lines.append(f"Pad 手动请求键盘 {keyboard[1]} 次，手动打开输入法 {keyboard[2]} 次。")
            break
    for source, rows, prefix in (
        ("Mac", reversed(log), r"[0-9]+(?:\.[0-9]+)? TL_PHASE mac-route"),
        ("Pad", (line for row in reversed(samples) for line in row[2].splitlines()), "PAD_ROUTE"),
    ):
        for row in rows:
            if re.fullmatch(prefix + r"(?: [0-9]{1,12}){6}", row):
                small, large, relay, errors, up, down = map(int, row.split()[-6:])
                lines.append(f"{source} 后台探测直连应答小包 {small} 次、大包 {large} 次，"
                             f"中继先应答 {relay} 次，失败或超时 {errors} 次。"
                             f"优先直连 {up} 次，回退 {down} 次。")
                break
    for source, rows, prefix in (
        ("Mac", reversed(log), r"[0-9]+(?:\.[0-9]+)? TL_PHASE mac-p2p"),
        ("Pad", (line for row in reversed(samples) for line in row[2].splitlines()), "PAD_P2P"),
    ):
        for row in rows:
            if re.fullmatch(prefix + r"(?: [0-9]{1,12}){5} [012]", row):
                local, peer, sent, received, replies, state = map(int, row.split()[-6:])
                mapping = ("未知", "相同", "不同")[state]
                lines.append(f"{source} 末次公网候选本机 {local} 个、对端 {peer} 个，"
                             f"UDP 发现包累计发出 {sent}、认证收到 {received}。"
                             f"最近一轮 IPv4 STUN 应答 {replies} 次，观察到的映射{mapping}。")
                break
    for row in reversed(log):
        if re.fullmatch(r"[0-9]+(?:\.[0-9]+)? TL_PHASE mac-traffic(?: [0-9]{1,12}){3}", row):
            direct, relay, other = map(int, row.split()[-3:])
            lines.append(f"Mac 累计收包字节数，直连 {direct}，中继 {relay}，其他 {other}。")
            break
    if not samples:
        lines.append("没有本轮 Pad 连接统计，无法判断画面与手势表现。")
    else:
        sizes = sorted({(int(w),int(h)) for row in samples
                        for w,h in re.findall(r"^视频像素 ([0-9]{1,4})×([0-9]{1,4})。$", row[2], re.M)
                        if 2 <= int(w) <= 4096 and 2 <= int(h) <= 4096})
        if sizes:
            lines.append("Pad 解码过的画面尺寸为 " + "、".join(f"{w}×{h}" for w,h in sizes) + " 像素。")
        if (folder/'gestures-only').exists():
            lines.append("\n本轮未启动运动条。")
        else:
            lines.append("\n运动条采样窗口")
            lines.extend(_motion(folder, samples, log))
        lines.append("\n本次连接累计（截至 Pad 末次有效采样）")
        session = _relay_records(log, 0, samples[-1][1])
        if session["intake"]:
            lines.append(_intake(session["intake"]))
        if session["large"]:
            lines.append(_large(session["large"]))
        if session["train"]:
            lines.append(_train(session["train"]))
        if session["burst"]:
            lines.append(_burst(session["burst"]))
        if session["split"]:
            lines.append(_split(session["split"]))
        lines.extend(_gestures(samples[-1][2]))
        lines.extend(_video(samples[-1][2]))
    relay = [list(map(int,line.split()[3:])) for line in log
             if re.fullmatch(_STAMP + r" TL_PHASE udp-flow(?: [0-9]{1,12}){7}",line)]
    edge = list(_edge(log, 0, math.inf))
    if relay or edge:
        lines.append("\n中继全程统计（可能包含 Pad 末次采样之后的记录）")
    if relay:
        host_gap, pad_gap, host_count, pad_count, to_pad, to_host, errors = zip(*relay)
        lines.append(f"北京 UDP 中继 {len(relay)} 段统计，含认证探测。"
                     f"来自 Mac {sum(host_count)} 包，最长间隔 {max(host_gap)} ms。"
                     f"来自 Pad {sum(pad_count)} 包，最长间隔 {max(pad_gap)} ms。"
                     f"发往 Pad {sum(to_pad)} 字节，发往 Mac {sum(to_host)} 字节，本地发送失败 {sum(errors)} 次。")
    lines.extend(edge)
    mac = list(_mac_routes(log))
    if mac:
        _, udp, tcp, _ = mac[-1]
        lines.append(f"\n截至 Mac 末次中继采样，Mac 中继收包累计 UDP {udp} 字节，TCP {tcp} 字节。")
    if mac or any(_pad_route(row[2])[1] for row in samples):
        lines.append("UDP 和 TCP 已计入中继总数。直连也可使用快速档，实际中继流量以各端收包增量为准。")
    return "\n".join(lines)
