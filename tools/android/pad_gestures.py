"""One-shot read-only USB check for the user's Xiaomi Pad 6 Pro. No raw log files."""
import argparse
import re
import subprocess
import time

MODEL = "23046RP50C"
PACKAGE = "dev.leo.touchlab"
KEYS = ("enable_three_gesture", "three_gesture_down", "three_gesture_long_press",
        "three_gesture_horizontal")
VALUES = {"0", "1", "true", "false", "none", "screen_shot", "partial_screen_shot",
          "split_screen", "split_screen_gesture"}
TAGS = ("InputDispatcher", "MiuiMultiFingerGestureManager", "MiuiMultiFingerGesture",
        "MiuiThreeFingerDownGesture", "MiuiThreeFingerLongPressGesture",
        "MiuiThreeFingerHorizontalGesture")
LENGTH = 20


class Unavailable(Exception):
    pass


def adb(*args):
    try:
        proc = subprocess.run(["adb", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=12, text=True, errors="replace")
    except (OSError, subprocess.TimeoutExpired):
        raise Unavailable("ADB 不可用或请求超时。") from None
    if proc.returncode:
        raise Unavailable("未能从指定 USB 平板读取数据。请核对连接、授权或系统限制。")
    return proc.stdout.strip()


def connect():
    # Match the model before any shell command. Pin transport across disconnects.
    devices = [s.split() for s in adb("devices", "-l").splitlines()
               if "model:" + MODEL in s.split() and len(s.split()) >= 3]
    if len(devices) != 1 or devices[0][1] != "device":
        raise Unavailable("未找到唯一已授权的 23046RP50C，未读取设备内容。")
    fields = devices[0]
    transport = next((f[13:] for f in fields if f.startswith("transport_id:")), "")
    if not transport.isdecimal() or adb("-d", "get-serialno") != fields[0]:
        raise Unavailable("无法核对唯一的 USB 连接，已停止。")

    def read(command):
        return adb("-t", transport, "shell", command)

    if read("getprop ro.product.model") != MODEL:
        raise Unavailable("平板型号不匹配。")
    return read


def check_settings(read):
    print("已确认 Pad 6 Pro。下列候选配置只说明当前读数，不能确定拦截来源。")
    for key in KEYS:
        value = read("settings --user current get system " + key)
        if value not in VALUES:
            value = "无读数" if value in ("", "null") else "未识别或读取受限"
        print(" ", key, value)


def focused(read):
    # Filter on-device. Never return other window titles.
    return read("dumpsys window windows | grep -E 'mCurrentFocus=.*dev[.]leo[.]touchlab/' "
                "| wc -l").strip() == "1"


def classify(text):
    hints = (("partial_screen_shot|partial.?screen.?shot|threefingerlongpress|three_gesture_long_press", "局部截图或长按"),
             ("screen.?shot|threefingerdown|three_gesture_down", "截图或下滑"),
             ("split.?screen|threefingerhorizontal|three_gesture_horizontal", "分屏或横滑"),
             ("multifinger|multi.?finger|three.?finger|three_gesture", "多指手势"),
             ("miui[.]home|recents|quickstep", "桌面导航"),
             ("gesture monitor", "手势监听"))
    return next((label for pattern, label in hints if re.search(pattern, text, re.I)), "未识别")


def summarize(lines, start, end, pid):
    """Keep only relative timing and categories. No log text or channel IDs."""
    events = []
    for line in lines.splitlines():
        fields = re.match(r"^\s*(\d{10}\.\d+)\s+(\d+)\s+\d+\s+[VDIWEF]\s+(\w+)\s*:\s*(.*)$", line)
        if not fields:
            continue
        stamp, source, tag, msg = fields.groups()
        at = float(stamp)
        if source != pid or tag not in TAGS or not start <= at < end:
            continue
        if tag == "InputDispatcher":
            steal = re.search(r"Channel (.+?) is stealing input gesture .*? from (.+)$", msg)
            if not steal or not re.search(r"\bdev\.leo\.touchlab(?=[/\s\],]|$)", steal[2]):
                continue
            result = "明确从触界接走触摸，通道分类线索为" + classify(steal[1])
        else:
            result = "同期系统标签 " + tag + "，内容线索为" + classify(msg + " " + tag)
        events.append((round((at-start)*1000), result))
    return events


def observe(read):
    if not focused(read):
        raise Unavailable("请在平板上手动打开触界全屏后再测。未读取系统日志。")
    pid = read("pidof system_server")
    now = read("date +%s")
    if not re.fullmatch(r"[1-9][0-9]*", pid) or not re.fullmatch(r"\d{10}", now):
        raise Unavailable("无法确认系统进程或时间。")
    start = int(now) + 1
    time.sleep(1)
    print("接下来 20 秒内，在触界中自然三指横滑三次，其间留约两秒。", flush=True)
    time.sleep(LENGTH)
    if read("pidof system_server") != pid:
        raise Unavailable("系统进程发生变化，本次结果无效。")
    if not focused(read):
        print("结束时触界已不在前台，同期标签可能无关。")
    # Bounded, tag-filtered history, without clearing buffers or changing log levels.
    logs = read("logcat -b system -b main -d -v epoch --pid=" + pid +
                " -t " + str(start) + ".000 " + " ".join(t + ":V" for t in TAGS) + " '*:S'")
    events = summarize(logs, start, start + LENGTH, pid)
    for ms, summary in events[:60]:
        print(f"+{ms:5d} ms  {summary}")
    if len(events) > 60:
        print("仅显示前 60 条相关记录。")
    if not any(item.startswith("明确") for _, item in events):
        print("未找到明确从触界接走触摸的记录。日志可能不可见，不能据此排除拦截。")
    print("同期标签不等于手势触发，多指通道也不能单独区分截屏和分屏。")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--observe", action="store_true", help="在触界前台观察 20 秒，仅输出分类摘要")
    args = parser.parse_args()
    try:
        reader = connect()
        check_settings(reader)
        if args.observe:
            observe(reader)
    except Unavailable as exc:
        parser.exit(1, str(exc) + "\n")
