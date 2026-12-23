"""Offline report for one Pad run. Never echo log text or device identifiers."""
import json
import math
from pathlib import Path
import re
from statistics import median

# Use the same allowlist for live capture and offline reading. Only bounded
# unsigned ASCII decimals belong in Mac relay counters.
RELAY_RECORD = r"(flow|recovery|window|pipeline|delivery)((?: [0-9]{1,12}){6})"
_BYTES = r"(0|[1-9][0-9]{0,11})"
_PAD_MESH = re.compile(rf"^PAD_MESH direct={_BYTES} relay={_BYTES} other={_BYTES}$", re.M)
_PAD_UDP = re.compile(rf"^PAD_UDP udp={_BYTES} tcp={_BYTES} fast=([01])$", re.M)
_MAC_UDP = re.compile(rf"([0-9]{{1,12}}(?:\.[0-9]{{1,9}})?) TL_PHASE mac-udp {_BYTES} {_BYTES} ([01])")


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
        m = re.fullmatch(r"([0-9]{1,12}(?:\.[0-9]{1,9})?) TL_PHASE (video-paused|video-resumed)", line)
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
    fields = (
        (r"^关键帧补片请求 # 次，共 # 片。", "关键帧补片请求 {} 次，共 {} 片。"),
        (r"^组帧 [0-9]+ 帧，丢弃 # 帧，恢复 [0-9]+ 片，请求关键帧 # 次，其中静止补帧实际发送 # 次",
         "组帧丢弃 {} 帧，关键帧请求 {} 次，其中静止补帧 {} 次。"),
        (r"解码队列溢出 # 次", "解码队列溢出 {} 次。"),
        (r"^443 解码 · 第七帧起接收 # 帧", "紧凑连续帧中，第七帧起额外保留 {} 帧。"),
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
    records = {"flow": [], "recovery": [], "window": [], "pipeline": [], "delivery": []}
    for line in log:
        match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?) TL_PHASE " + RELAY_RECORD, line)
        if match and begin < float(match[1]) <= end:
            records[match[2]].append(tuple(map(int, match[3].split())))
    return records


def _relay(log, begin, end):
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
    if records["delivery"]:
        samples, peak, pace, repairs, overrides, size = zip(*records["delivery"])
        delay = f"相对排队延迟峰值 {max(peak)} ms" if sum(samples) else "未观测到排队延迟样本"
        yield (f"Mac 收到 {sum(samples)} 条送达反馈，{delay}。发包目标采样 {min(pace)}–{max(pace)} kbps，"
               f"实际补发 {sum(repairs)} 片，关键帧因组帧时限提速 {sum(overrides)} 次，最长关键帧 {max(size)} 字节（含封装）。")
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
    return result


def _gestures(counts):
    # Capture only explicit numeric fields. Never interpolate a raw reason or line.
    totals, split = _pad_route(counts)
    if totals:
        yield "接收字节数，直连 {}，中继 {}，其他 {}。".format(*totals)
    if split:
        yield f"其中 Pad 中继收包累计 UDP {split[0]} 字节，TCP {split[1]} 字节。"
    fields = (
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
    phases = {line.split()[-1] for line in log
              if re.fullmatch(r"[0-9]+(?:\.[0-9]+)? TL_PHASE [a-z-]+", line)}
    lines = ["Mac 本轮曾开启实测。" if "live-on" in phases else "未记录到 Mac 开启实测。"]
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
    if not samples:
        lines.append("没有本轮 Pad 连接统计，无法判断画面与手势表现。")
    else:
        sizes = sorted({(int(w),int(h)) for row in samples
                        for w,h in re.findall(r"^视频像素 ([0-9]{1,4})×([0-9]{1,4})。$", row[2], re.M)
                        if 2 <= int(w) <= 4096 and 2 <= int(h) <= 4096})
        if sizes:
            lines.append("Pad 解码过的画面尺寸为 " + "、".join(f"{w}×{h}" for w,h in sizes) + " 像素。")
        lines.append("\n运动条采样窗口")
        lines.extend(_motion(folder, samples, log))
        lines.append("\n本次连接累计（截至 Pad 末次有效采样）")
        lines.extend(_gestures(samples[-1][2]))
        lines.extend(_video(samples[-1][2]))
    relay = [list(map(int,line.split()[3:])) for line in log
             if re.fullmatch(r"[0-9]+(?:\.[0-9]+)? TL_PHASE udp-flow(?: [0-9]{1,12}){7}",line)]
    if relay:
        host_gap, pad_gap, host_count, pad_count, to_pad, to_host, errors = zip(*relay)
        lines.append(f"\n北京 UDP 中继 {len(relay)} 段统计，含认证探测。"
                     f"来自 Mac {sum(host_count)} 包，最长间隔 {max(host_gap)} ms。"
                     f"来自 Pad {sum(pad_count)} 包，最长间隔 {max(pad_gap)} ms。"
                     f"发往 Pad {sum(to_pad)} 字节，发往 Mac {sum(to_host)} 字节，本地发送失败 {sum(errors)} 次。")
    mac = list(_mac_routes(log))
    if mac:
        _, udp, tcp, _ = mac[-1]
        lines.append(f"\n截至 Mac 末次中继采样，Mac 中继收包累计 UDP {udp} 字节，TCP {tcp} 字节。")
    if mac or any(_pad_route(row[2])[1] for row in samples):
        lines.append("UDP 和 TCP 已计入中继总数。直连也可使用快速档，实际中继流量以各端收包增量为准。")
    return "\n".join(lines)
