"""Read the current TouchLab session and its video presentation times over USB."""
import re
import shlex
import subprocess
import time


def _adb(command):
    try:
        return subprocess.check_output(
            ["adb", "-d", "shell", command], text=True, timeout=6,
            stderr=subprocess.DEVNULL, errors="replace").strip()
    except (OSError, subprocess.SubprocessError):
        raise RuntimeError("无法读取 USB 平板，请检查数据线和调试授权。") from None


# Match entire lines from LivePanel.liveStats(). Unknown text and dynamic
# exception messages never enter the recording, even beside a valid metric.
_DURATION = re.compile(r"持续时间 [0-9]{1,12} 毫秒(?:，低延迟 Wi-Fi (?:未请求|不可用|已请求|未获支持|释放时系统服务不可用))?。")
_PROGRESS = "进度回执 # 次，往返中位数 # ms，P95 # ms，最长 # ms"
_METRICS = re.compile("|".join((
    "组帧 # 帧，丢弃 # 帧，恢复 # 片，请求关键帧 # 次，其中静止补帧实际发送 # 次",
    "提交显示 # 帧，解码前丢弃 # 帧，跳过旧输出 # 帧，解码异常 # 次。",
    "手势通道 · 最长无有效回执 # 毫秒，恢复成功 #/# 次。"
    "(?:最近触发原因为(?:手势队列拥堵|单次手势持续 30 秒|终点首发后 (?:450|800) 毫秒未确认|松手后 300 毫秒未确认|手势回执中断)。)?"
    "空闲心跳补发 # 次。",
    "空闲确认 # 次，正常心跳回执 # 次(?:，往返中位数 # 毫秒，P95 # 毫秒)?。",
    "公网终点回执 · 停发后收到 # 次，超时 # 次，首发至回执最长 # 毫秒。",
    "公网迟到回执 · 保留原有效期，心跳 # 次，进度 # 次。",
    "输入资格 · 当前有效 [01]，距上次有效输入回执 # 毫秒，距上次手势回执 # 毫秒。",
    "三指保活 · 主动补发 # 次，按住时超时 # 次，最近超时输入回执年龄 # 毫秒，手势回执年龄 # 毫秒，发送最长间隔 # 毫秒。",
    "连接后 # 毫秒 · 三指 · 手势中 · 手势回执中断 · 距上次手势回执 # 毫秒"
    " · 距上次有效输入回执 # 毫秒(?: · 距上次画面状态回执 # 毫秒)?",
    "公网三指终点 · 超过 450 毫秒后确认 # 次。",
    "三指结果查询 · 发起 # 次，完成 # 次，中止 # 次，未确认 # 次。",
    "公网单指移动 · 停发 # 次，新心跳确认 # 次。",
    "最近一次实时连接 · 平板发起 # 次，提交 # 次，取消 # 次。",
    "(?:实测|预演) · (?:尚无进度回执|" + _PROGRESS + ")。Mac 回复完成 # 次，取消 # 次，中止 # 次。",
    "(?:三指|拖动|双指滚动)" + _PROGRESS + "。",
    "直接触控回执 · Mac 完成 # 次，取消 # 次，中止 # 次。",
    "画面状态回执 · 最长间隔 # 毫秒，超时遮蔽 # 次。",
    "443 恢复 · 同一进度重复请求 # 次，延时补齐预测帧 # 帧，关键帧 # 帧。",
    "组帧超时 · 缺前序 # 次，预测帧 # 次，关键帧 # 次。窗口挤出 # 次，宽限补齐 # 帧，其中单帧延长补齐 # 帧。",
    "关键帧 # 帧，首片到补齐至少 33 ms 共 # 帧，后续起发间隔至少 33 ms 共 # 次。",
    "连续帧 # 对，起发间隔合计 # ms，另有起发相隔至少 250 ms 共 # 对。",
    "连续帧交付间隔至少 50 ms 共 # 次，起发已达 # 次，首片才达 # 次，组帧交付才达 # 次，最长 # ms。另有跳号长间隔 # 次。",
    "画面接收 · 满 64 包 # 批，等待读取至少 30 ms 共 # 次，最长 # ms，单批处理至少 30 ms 共 # 次，最长 # ms。",
    "短时突发额外接收 # 帧，解码队列溢出 # 次。",
    "443 解码 · 第七帧起接收 # 帧，队列峰值 # 帧。",
    "443 解码恢复 · 短时衔接 # 帧，等待超限 # 次，容量超限 # 次。",
    "443 解码突发 · 扩容接收 # 帧，溢出时最多 # 字节，跨度最长 # 微秒，近期有输出 # 次，无输出 # 次。",
    "443 组帧 · 大预测帧 # 帧，交付才达 50 ms 共 # 次，首片至交付至少 33 ms 共 # 次，最长 # ms。",
    "443 送显 · 相邻帧分开预约 # 次。",
    "443 时序 · 上帧尚未到期 # 次，间隔不足一次刷新 # 次，积压追赶 # 次。",
    "三指提交 · 收到 # 次，入队 # 次，终点首发 # 次，完成 # 次，中止 # 次，已发未确认 # 次。",
    "三指未发送 · 输入暂停 # 次，无匹配 # 次，参数无效 # 次，排队过期 # 次，前序迟到 # 次，恢复清队 # 次，模式变更 # 次，关闭 # 次，进度中止 # 次。",
    "(?:按时间戳呈现|直接呈现)，渲染回调 # 次(?:，组帧至渲染时间戳中位数 # ms，P95 # ms)?。",
    "显示选项 · (?:匀速|标准|刷新对齐)，对齐提交 # 帧，刷新周期 # 微秒。",
    "443 (?:中继|传输) · 屏幕报告 # Hz，匀速预约累计 # ms，最长 # 微秒。",
    "匀速调度 · 提前帧等待 # 次，累计 # ms，匀速提交 # 帧，追赶 # 帧。",
    "触控区 #×#，画面区域 #×#。",
    "视频像素 #×#。",
    "关键帧补片请求 # 次，共 # 片。",
    "预测帧补片请求 # 次，其中整帧 # 次，请求后补齐 # 帧。",
    "预测帧恢复 · 依赖失效 # 帧，补片超时 # 次，跨组补片 # 次。",
    "PAD_MESH direct=# relay=# other=#",
    "PAD_UDP udp=# tcp=# fast=[01]",
    "PAD_PROBE sent=# sendMaxMs=# writeMaxMs=# errors=# echoes=# echoMaxMs=#",
    "PAD_DISCOVERY stun=[01] public=[01]",
    "PAD_ROUTE(?: #){6}",
    "PAD_WIFI held=[01]",
    "PAD_SESSION frame=# control=# focus=# edited=# rejected=# ime=# imeMaxMs=#"
    "(?: inputPauses=# autoResume=# earlyTarget=#(?: quietResumes=#)?)?",
    "PAD_KEYBOARD keyboardRequests=# manualIme=#",
    "三指采样 · 进度变化 # 次，边界未变 # 次，区间未变 # 次。",
    "三指发送 · 进度变化 # 次，重复保活 # 次。",
    "PAD_P2P(?: #){5} [012]",
)).replace("#", "[0-9]{1,12}"))


def _counts(raw):
    items = []
    for block in re.split(r"\n\s*ACTIVITY ", raw):
        current = block.partition("TouchLab  ")[2].partition("前一次连接摘要")[0]
        rows = [line.strip() for line in current.splitlines()]
        if rows and _DURATION.fullmatch(rows[0]):
            items.append("\n".join([rows[0]] + [r for r in rows[1:] if _METRICS.fullmatch(r)]))
    return max(items, key=len, default="")


def _layers():
    rows = _adb("dumpsys SurfaceFlinger --list | grep -F 'dev.leo.touchlab/' | grep -F SurfaceView || true")
    names = set()
    for row in rows.splitlines():
        key = row.removeprefix("RequestedLayerState{").split(" parentId=")[0].strip("} ")
        if ("Background" not in key and "SurfaceView" in key and "dev.leo.touchlab/" in key
                and re.fullmatch(r"[\w .\[\]():/#-]+", key)):
            names.add(key)
    return sorted(names, key=lambda k: "BLAST" not in k)


def _timestamps(layer):
    result = set()
    for line in _adb("dumpsys SurfaceFlinger --latency " + shlex.quote(layer)).splitlines():
        fields = line.split()
        if len(fields) == 3 and all(re.fullmatch("[0-9]{1,19}", n) for n in fields):
            _, present, ready = map(int, fields)
            if 0 < ready <= present < 2**63 - 1:
                result.add(present)
    return result


class PadSampler:
    def __init__(self):
        self._checked = False
        self._reset()

    def _reset(self):
        self._layer = None
        self._latest = 0
        self._empty = 0

    def check(self):
        self._checked = False
        self._reset()
        if (_adb("getprop ro.product.model") != "23046RP50C"
                or _adb("getprop ro.product.device") != "liuqin"):
            raise RuntimeError("请通过 USB 仅连接这台 Pad 6 Pro。")
        if not _adb("pm path dev.leo.touchlab").startswith("package:"):
            raise RuntimeError("请先在 Pad 6 Pro 上安装触界。")
        self._checked = True

    def _new_presentations(self):
        if not self._layer or self._empty >= 5:
            # The first poll contains frames from before this trial. Baseline
            # each new surface on its latest valid presentation timestamp.
            latest, active = 0, None
            for candidate in _layers():
                stamp = max(_timestamps(candidate), default=0)
                if stamp > latest:
                    latest, active = stamp, candidate
            self._empty = 0
            if self._layer != active:
                self._layer, self._latest = active, latest
                return []
        if not self._layer:
            return []
        new = sorted(t for t in _timestamps(self._layer) if t > self._latest)
        if new:
            self._latest, self._empty = new[-1], 0
        else:
            self._empty += 1
        return new

    def sample(self):
        if not self._checked:
            self.check()
        begin = time.monotonic()
        counts = _counts(_adb("dumpsys activity dev.leo.touchlab/.MainActivity touchlab-stats"))
        if "提交显示 " in counts:
            present = self._new_presentations()
        else:
            self._reset()
            present = []
        return dict(begin=begin, end=time.monotonic(), counts=counts, present=present)
