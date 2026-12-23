"""Regenerate the offline Pad relay comparison from six local motion windows.

From the project root run python3 -B tools/mesh/pad_compare.py.
Only the report is written. There is no live session or device access.
"""
from bisect import bisect_left
from math import ceil
from pathlib import Path
import re
from statistics import median

from pad_report import _samples, summarize

ROOT = Path(__file__).resolve().parents[2]
RUNS = ROOT / ".build" / "mesh" / "pad-runs"
OUTPUT = ROOT / "docs" / "Pad-0.1.26-公网对照.html"
SOURCE = ("20261223-113904-7ajeurd6", "20261223-120242-tfjqk8wd")
VERSIONS = ("v0.1.25", "v0.1.26")
CUTS = (25, 50, 100, 250)


def read_window(folder):
    """Match pad_report._motion, retaining only derived numbers for the HTML."""
    reference = summarize(folder).split("本次连接累计")[0]
    if "视频图层呈现" not in reference or "显示模式为匀速。" not in reference:
        raise ValueError("运动条数据缺失或显示模式已变更")
    bar = (folder / "motion.log").read_text().splitlines()
    start, stop = [float(line.split()[1]) for line in (bar[0], bar[-1])]
    rows = [s for s in _samples(folder) if s[0] >= start+2.8 and s[1] <= stop-2.5]
    a, b = rows[0], rows[-1]
    duration = b[0] - a[0]

    def delta(prefix):
        old, new = [re.search(prefix + r"([0-9]{1,12})", s[2]) for s in (a, b)]
        if not old or not new or int(new[1]) < int(old[1]):
            raise ValueError("缺少窗口计数或计数已重置")
        return int(new[1])-int(old[1])

    if delta("relay=") <= 0 or delta("direct=") or delta("other="):
        raise ValueError("窗口未完全使用中继")
    # The first SurfaceFlinger batch may contain buffered pre-window frames.
    pts = sorted({p for sample in rows[1:] for p in sample[3] if type(p) is int and 0 < p < 2**63-1})
    gaps = [(y-x)/1e6 for x, y in zip(pts, pts[1:])]
    histogram = [0]*(len(CUTS)+1)
    stalls = []
    for point, gap in zip(pts, gaps):
        histogram[bisect_left(CUTS, gap)] += 1
        if gap > 100:
            stalls.append(((point-pts[0])/1e9, gap/1000))
    blocked = []
    for line in (folder / "phases.log").read_text().splitlines():
        hit = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?) TL_PHASE flow((?: [0-9]{1,12}){6})", line)
        if hit and a[0] < float(hit[1]) <= b[0]:
            blocked.append(int(hit[2].split()[4]))
    fps = len(gaps)*1e9/(pts[-1]-pts[0])
    p95 = sorted(gaps)[ceil(.95*len(gaps))-1]
    requests = delta("请求关键帧 ")
    checks = (f"视频图层呈现 {fps:.2f}", f"P95 {p95:.1f} ms", f"超过 100 ms 共 {len(stalls)} 次",
              f"关键帧请求 {requests} 次", f"发送受限约 {sum(blocked)} ms")
    if not blocked or not all(s in reference for s in checks):
        raise ValueError("计数与单轮报告不一致")
    return dict(duration=duration, assembled=delta("组帧 ")/duration,
                submitted=delta("提交显示 ")/duration, fps=fps, pairs=len(gaps),
                hist=histogram, stalls=stalls, count=len(stalls), longest=max(gaps),
                p50=median(gaps), p95=p95, requested=requests, blocked=sum(blocked),
                lost=delta(r"组帧 [0-9]+ 帧，丢弃 "), swipes=delta("平板发起 "))


def overview(pairs):
    out = []
    for key, label, fmt, factor in (("count", "画面间隔超过 100 ms（次）", "d", 1),
                                    ("requested", "关键帧请求（次）", "d", 1),
                                    ("blocked", "Mac 发送受限时长（秒）", ".2f", .001)):
        x, y = (sum(row[i][key] for row in pairs)*factor for i in (0, 1))
        out.append(f'<div class="stat"><div>{label}</div>'
                   f'<p>{x:{fmt}}<span class="arrow">→</span><b>{y:{fmt}}</b></p>'
                   f'<small>本次少了 {(1-y/x):.1%}</small></div>')
    return "".join(out)


def option(n, pair):
    a, b = pair
    return (f'<label for="r{n}" id="tab{n}">第{n}轮'
            f'<span>{a["fps"]:.2f} <span class="arrow">→</span> <b>{b["fps"]:.2f}</b></span>'
            f'<small>长间隔 {a["count"]} → {b["count"]} 次</small></label>')


def timeline(pair):
    # Each mark spans the real duration of one >100 ms gap. The two local
    # timelines are independent, anchored on their first observed presentation.
    seconds = 36
    lanes = []
    for i, row in enumerate(pair):
        spans = "".join(f'<i style="left:{x/seconds:.5%};width:{width/seconds:.5%}"></i>'
                        for x, width in row["stalls"])
        lanes.append(f'<div class="lane c{i}"><b>{VERSIONS[i]}</b>'
                     f'<div class="track" aria-hidden="true">{spans}</div>'
                     f'<strong>{row["count"]} 次</strong></div>')
    ticks = "".join(f'<span>{x}</span>' for x in range(0, seconds+1, 6))
    return (f'<h3>长间隔出现的时间</h3>'
            f'<p class="hint">从各自第一帧开始计时，色块宽度对应超过 100 ms 的帧间隔时长。</p>'
            f'{"".join(lanes)}<div class="lane axis"><span>秒</span><div>{ticks}</div></div>')


def distribution(pair):
    groups = []
    labels = ("≤ 25", "25–50", "50–100", "100–250", "> 250")
    for k, label in enumerate(labels):
        marks = []
        for i, row in enumerate(pair):
            count = row["hist"][k]
            frac = count/row["pairs"]
            marks.append(f'<div class="bar c{i}"><div><i style="width:{frac:.4%}"></i></div>'
                         f'<strong>{frac:.1%}</strong><span>{count} 次</span></div>')
        groups.append(f'<div class="bin"><span>{label}</span><div>{"".join(marks)}</div></div>')
    return (f'<h3>相邻画面间隔分布</h3>'
            f'<p class="hint">单位为毫秒，分组含上界。占比按该轮全部相邻帧对计算。</p>'
            f'<div class="key"><span class="c0">上行 {VERSIONS[0]}</span>'
            f'<span class="c1">下行 {VERSIONS[1]}</span></div>{"".join(groups)}')


def table(pair):
    specs = (("duration", "有效采样（秒）", ".2f"), ("assembled", "组帧（帧/秒）", ".2f"),
             ("submitted", "提交显示（帧/秒）", ".2f"), ("fps", "实际呈现（帧/秒）", ".2f"),
             ("p50", "间隔中位数（ms）", ".1f"), ("p95", "间隔 P95（ms）", ".1f"),
             ("longest", "最长间隔（ms）", ".1f"), ("count", "长间隔（次）", "d"),
             ("lost", "组帧丢弃（帧）", "d"), ("requested", "关键帧请求（次）", "d"),
             ("blocked", "发送受限（ms）", "d"))
    body = []
    for key, name, fmt in specs:
        css = ' class="em"' if key in ("fps", "count", "requested", "blocked") else ""
        cells = "".join(f'<td>{row[key]:{fmt}}</td>' for row in pair)
        body.append(f'<tr{css}><th scope="row">{name}</th>{cells}</tr>')
    return ('<table><caption>同轮指标</caption><thead><tr><th scope="col">项目</th>'
            f'<th scope="col">{VERSIONS[0]}</th><th scope="col">{VERSIONS[1]}</th></tr></thead>'
            f'<tbody>{"".join(body)}</tbody></table>')


def panel(n, pair):
    description = ("旧版采样窗口内有两次三指手势，新版为纯画面预演。" if n == 1
                   else "两版的采样窗口内都没有新增三指手势。")
    return (f'<section class="panel p{n}" aria-labelledby="tab{n}">'
            f'<p class="note">第{n}轮 · {description}</p>{timeline(pair)}'
            f'<div class="cols"><div>{distribution(pair)}</div>{table(pair)}</div></section>')


HTML = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>触界 · Pad 6 Pro 公网中继画面对照</title>
<style>
*{box-sizing:border-box}
:root{--ink:#142f39;--old:#5b668a;--new:#006c62;--rule:#d9e2e4;--soft:#edf8f4}
body{margin:0;background:#f2f5f6;color:var(--ink);font:16px/1.55 -apple-system,BlinkMacSystemFont,
 "PingFang SC","Noto Sans CJK SC",sans-serif;font-variant-numeric:tabular-nums}
main{width:min(1080px,94%);margin:32px auto}
header,.key,.top,.stat p{display:flex;align-items:center;gap:14px;flex-wrap:wrap}
header{font-weight:650;font-size:14px;letter-spacing:.03em}
header strong{font-size:18px;margin-right:auto}
header strong:before{content:"";display:inline-block;width:8px;height:15px;margin-right:19px;
 background:var(--new);border-radius:2px;box-shadow:10px -4px #55ac9f}
header time,.hint,small,details,.note{color:#536871;font-size:14px}
.top{justify-content:space-between;margin:18px 0}
h1,h2,h3,p,.stat p{margin:0}h1{font-size:clamp(26px,4vw,36px);letter-spacing:-.03em}
h2{font-size:21px}h3,caption{font-size:18px;font-weight:650;text-align:left}
.c0{--c:var(--old)}.c1{--c:var(--new)}
.key{font-size:14px;gap:16px;font-weight:650}.key span{color:var(--c)}
.key span:before{content:"";background:var(--c);display:inline-block;width:11px;height:11px;border-radius:3px;margin-right:6px}
.stats,.tabs{display:grid;grid-template-columns:repeat(3,minmax(0,1fr))}
.stats,.panel,details{border:1px solid var(--rule);background:white;border-radius:18px}
.stat{margin:19px 0;padding:0 clamp(16px,2.7vw,30px)}
.stat+.stat{border-left:1px solid var(--rule)}
.stat p{margin:3px 0;color:var(--old);font-weight:600;gap:.4em;font-size:clamp(23px,3vw,34px)}
.stat b,label b{color:var(--new);font-weight:700}
.stat small{color:var(--new)}.arrow{font-weight:400;color:#7a8a92}
.lede{margin:16px 0 24px}
.tabs{gap:10px;margin-top:12px}
label{padding:12px 18px;border:1px solid #cdd9dc;border-radius:14px;cursor:pointer;line-height:1.6;
 font-weight:600;color:#344c55;background:#f8fbfb;touch-action:manipulation}
label>span{display:block;font-size:clamp(18px,2.5vw,23px);color:var(--old)}
label small{font-weight:400}
input{position:absolute;inline-size:1px;block-size:1px;opacity:0}
#r1:checked~.tabs #tab1,#r2:checked~.tabs #tab2,#r3:checked~.tabs #tab3{
 border-color:var(--new);background:#e4f4ed;box-shadow:inset 0 0 0 1px var(--new)}
#r1:focus-visible~.tabs #tab1,#r2:focus-visible~.tabs #tab2,#r3:focus-visible~.tabs #tab3{
 outline:3px solid #267bd1;outline-offset:2px}
.panel{display:none;padding:20px clamp(16px,3vw,30px) 24px;margin-top:12px}
#r1:checked~.p1,#r2:checked~.p2,#r3:checked~.p3{display:block}
.note{margin-bottom:12px}
.hint{margin:4px 0 14px}
.lane{display:grid;grid-template-columns:66px 1fr 56px;gap:12px;align-items:center;
 font-size:14px;margin-top:8px;color:var(--c)}
.lane strong{text-align:right}
.track{position:relative;height:24px;background:#edf1f2;overflow:hidden;border-radius:4px}
.track:before{content:"";position:absolute;inset:0;background:linear-gradient(to right,#c8d2d6 1px,transparent 1px) repeat-x;background-size:16.66667%}
.track i{position:absolute;inset-block:3px;background:var(--c)}
.axis{color:#526771;font-size:12px;margin-top:4px}
.axis div{display:flex;justify-content:space-between}
.cols{display:grid;grid-template-columns:minmax(0,1fr) minmax(320px,1fr);gap:clamp(28px,4vw,54px);
 border-top:1px solid var(--rule);margin-top:18px;padding-top:20px}
.bin,.bar{display:grid;align-items:center;gap:8px;font-size:14px}
.bin{grid-template-columns:68px 1fr;margin-top:19px}
.bar{grid-template-columns:1fr 52px 55px;color:var(--c);text-align:right}
.bar div{background:#eef2f3;height:9px;border-radius:2px}
.bar i{display:block;height:100%;background:var(--c);border-radius:2px}
.bar span{color:#536871;font-size:13px}
table{width:100%;border-collapse:collapse;font-size:14px;align-self:start}
caption{margin-bottom:6px}
th,td{text-align:right;padding:6px 8px;border-bottom:1px solid #e4eaed}
th:first-child{text-align:left}tbody th{font-weight:450}
.em{background:var(--soft)}.em td,.em th{font-weight:650}
td:nth-child(2),th:nth-child(2){color:var(--old)}td:nth-child(3),th:nth-child(3){color:var(--new)}
details{padding:16px 22px;margin-top:16px}
summary{font-weight:650;cursor:pointer;color:var(--ink);font-size:16px}
details p{margin:8px 0 0}
@media(max-width:820px){.cols{grid-template-columns:1fr}.bar{grid-template-columns:1fr 60px 65px}.stat{padding:0 12px}label{padding:10px}}
@media(max-width:670px){
 main{margin:18px auto}.key{gap:10px}.stats{grid-template-columns:1fr}.stat{margin:0 14px;
 display:grid;align-items:center;grid-template-columns:1fr auto;gap:0 8px;padding:12px 0}
 .stat+.stat{border-left:0;border-top:1px solid var(--rule)}.stat div{font-size:14px}
 .stat p{grid-area:1/2/3/3;font-size:clamp(18px,5.6vw,24px);gap:.25em}
 .tabs{gap:5px}label{padding:9px 3px;text-align:center;font-size:14px;line-height:1.8}
 label>span{font-size:clamp(12px,3.45vw,18px)}label small{font-size:11px}
 .lane{gap:5px;grid-template-columns:50px 1fr 42px;font-size:12px}
 .bar{grid-template-columns:1fr 48px 50px}.bar,.bin{gap:4px;font-size:13px}.bin{grid-template-columns:58px 1fr}
 .panel{padding:14px}th,td{padding:7px 3px}table{font-size:13px}
 .top{gap:8px}header{gap:8px}header time{font-size:12px}}
@media print{body{background:white}main{width:100%;margin:0}.panel{display:block;break-inside:avoid}
 .stats,.panel,.tabs{print-color-adjust:exact}.cols{grid-template-columns:1fr 1fr}}
</style>
</head>
<body>
<main>
<header><strong>触界</strong><span>Pad 6 Pro · 443 公网中继</span><time datetime="2026-12-23">2026.12.23</time></header>
<div class="top"><h1>三轮画面流畅度对照</h1>
<div class="key"><span class="c0">v0.1.25</span><span class="c1">v0.1.26</span></div></div>
<div class="stats">__STATS__</div>
<p class="lede">以上为三轮采样合计。新版每轮的长间隔都比旧版少，第三轮仍出现 <strong>__MAX__ 秒</strong>的停顿。三轮实际呈现帧率均低于每秒 30 帧的传输上限。</p>
<h2>选择轮次查看实际呈现帧率</h2>
<p class="hint">左为 v0.1.25，右为 v0.1.26，单位为帧/秒。长间隔指相邻画面超过 100 毫秒才更新。</p>
<input type="radio" id="r1" name="round" checked>
<input type="radio" id="r2" name="round">
<input type="radio" id="r3" name="round">
<div class="tabs">__TABS__</div>
__PANELS__
<details open>
<summary>如何解读这次对照</summary>
<p>v0.1.26 测试时，Mac 和 Pad 接入同一局域网，触界强制经公网中继传输。尚未验证中国大陆和新加坡两地分别接入的情况。</p>
<p>两版都用「匀速」显示。旧版首轮含三指操作，新版三轮均为纯画面预演。两次独立会话的网络状况可能不同，差异不能完全归因于版本。</p>
<p>每轮运动条约 42 秒，剔除首 2.8 秒和末 2.5 秒后，保留完整采样，约 35.7 秒。呈现帧率与间隔来自 Pad 视频图层去重后的实际呈现时间戳。P95 表示 95% 的间隔不超过该值。</p>
<p>关键帧请求取 Pad 计数增量。Mac 发送受限时间按采样窗口内收到的分段报告估算，包含等待关键帧确认，另行统计的主动限速未计入。各轮均只统计运动条的采样时段。</p>
</details>
</main>
</body>
</html>
"""


def render():
    pairs = [tuple(read_window(RUNS / source / name) for source in SOURCE)
             for name in (".", "round-2", "round-3")]
    if [row["swipes"] for pair in pairs for row in pair] != [2, 0, 0, 0, 0, 0]:
        raise ValueError("手势数据与试验说明不符")
    for old, new in pairs:
        if not (new["count"] < old["count"] and new["fps"] < 30):
            raise ValueError("结果与试验说明不符")
    options = "".join(option(i, pair) for i, pair in enumerate(pairs, 1))
    panels = "".join(panel(i, pair) for i, pair in enumerate(pairs, 1))
    return (HTML.replace("__STATS__", overview(pairs)).replace("__MAX__", f'{pairs[-1][1]["longest"]/1000:.2f}')
            .replace("__TABS__", options).replace("__PANELS__", panels))


if __name__ == "__main__":
    OUTPUT.write_text(render(), encoding="utf-8")
