#!/usr/bin/env python3
"""Run a synthetic LAN preview against an already installed self-test APK."""
import argparse
import ipaddress
from pathlib import Path
import re
import socket
import subprocess as sp
import sys
import tempfile
import time
import os

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".build" / "redmi-gesture"
PACKAGE = "dev.leo.touchlab.devicetest"
RUNNER = PACKAGE + "/dev.leo.touchlab.DeviceTest"


def adb(*args):
    return sp.check_output(["adb", "-d", *args], text=True, timeout=9).strip()


def phone(model):
    if adb("shell", "getprop", "ro.product.model") != model:
        sys.exit("USB model mismatch")
    if f"instrumentation:{RUNNER} (target={PACKAGE})" not in adb("shell", "pm", "list", "instrumentation").splitlines():
        sys.exit("Install the separate TouchLab device test APK first")
    power = adb("shell", "dumpsys power |grep -m1 mWakefulness=")
    if "mWakefulness=Awake" not in power:
        sys.exit("The test device must already be awake")
    summary = adb("shell", "dumpsys activity dev.leo.touchlab/.MainActivity touchlab-stats")
    if "持续时间" in summary:
        sys.exit("A normal session is active")
    network = adb("shell", "ip -o -4 addr show wlan0")
    match = re.search(r"\binet (\d+\.\d+\.\d+\.\d+)/", network)
    if not match or not ipaddress.IPv4Address(match[1]).is_private:
        sys.exit("No private IPv4 Wi-Fi network")
    return match[1]


def verify(report, output, mode, outage, burst=False):
    # PROBE DONE means the local replay finished. Check what actually
    # crossed the LAN before accepting any of the three modes.
    if "SESSION status=peer_closed " not in report:
        sys.exit("Session did not close normally")
    if burst:
        repaired = re.search(r"组帧 (\d+) 帧，丢弃 \d+ 帧，恢复 (\d+) 片", output)
        shown = re.search(r"提交显示 (\d+) 帧", output)
        if ("BURST frame=1 dropped=3" not in report or
                "BURST confirmed=1 repairs_at_least=3 lost=0" not in report or
                not repaired or int(repaired[2]) < 3 or not shown or int(shown[1]) < 1):
            sys.exit("Missing first-frame repair confirmation or video output")
    if outage:
        gap = re.search(r"OUTAGE duration_ms=(\d+) control_drops=(\d+) video_drops=(\d+)", report)
        if not gap or int(gap[1]) < 1650 or min(int(gap[2]), int(gap[3])) == 0:
            sys.exit("Missing simulated outage on one or both channels")
        recovery = re.search(r"恢复成功 (\d+)/(\d+)", output)
        if not recovery or int(recovery[1]) == 0 or recovery[1] != recovery[2]:
            sys.exit("No confirmed link recovery")
    strokes = [dict(token.split("=", 1) for token in line.split()[1:])
               for line in report.splitlines() if line.startswith("STROKE ")]
    if mode == "edge":
        expected = [("drag","finished")]*3 + [("scroll","finished")]*4 + [("scroll","cancelled")]*3
        for test in ("SCROLL_THIRD", "SCROLL_THIRD_SWIPE"):
            if test+" add-third 双指滚动" not in output:
                sys.exit("第三指落下前未确认已开始双指滚动")
    else:
        count = 6 if mode == "stress" else 10
        # The Mac 0.1.20 probe calls the horizontal/vertical wire axes
        # four_h/four_v. Only Android can attest to the actual finger count.
        swipes = [("four_h","cancelled" if i==6 else "finished") for i in range(1,count+1)]
        results = re.findall(r"三指 (\d+) end ([A-Z]+) peak=(\d+)", output)
        if results != [(str(i), "RETRACTED" if i==6 else "ENDED", "3") for i in range(1,count+1)]:
            sys.exit("三指滑动的触点数或回拉结果不符")
        if mode == "stress":
            expected = [("drag","finished")]*4 + [("scroll","finished")]*6 + swipes
        else:
            expected = swipes + [("drag","finished")]*10 + [("scroll","finished")]*10
    if [(s["type"],s["result"]) for s in strokes] != expected or "end interrupted" in output:
        sys.exit("Mac 接收的手势数量、顺序或结束方式不符")
    if mode == "stress":
        first = strokes[0]
        if "拖动中额外触点 · 加入 1 次，离开 1 次。" not in output:
            sys.exit("长拖途中未确认第二指加入和离开")
        if (float(first["duration_ms"]) < 35000 or int(first.get("moves_after_31s", 0)) < 2
                or "drag 1 stationary" not in output or "drag 1 resumed" not in output):
            sys.exit("Long drag did not continue moving after 31 seconds")


def main(model, sample, mode, standby, pause, outage, burst=False):
    address = phone(model)
    result = Path(tempfile.mkdtemp(prefix="run-", dir=WORK))
    print("Output", result.relative_to(ROOT), flush=True)
    # Use a temporary, peer-restricted test-only listener. Real pairings never
    # pass through this runner. The synthetic session has no desktop access.
    output = ""
    env = dict(os.environ, TOUCHLAB_PROBE_PAUSE="1" if pause else "0",
               TOUCHLAB_PROBE_BURST="1" if burst else "0",
               TOUCHLAB_PROBE_OUTAGE="1" if outage else "0")
    with sp.Popen([WORK / "device-probe", sample, address], stdout=sp.PIPE, env=env) as mac:
        try:
            line = mac.stdout.readline(160)
            if not re.fullmatch(rb"TL1\|[\d.]+\|\d+\|[0-9a-f]{32}\n", line):
                sys.exit("Test host could not start")
            src = line.split(b"|")[1].decode()
            if not ipaddress.IPv4Address(src).is_private:
                sys.exit("Expected a private LAN interface")
            with socket.socket() as bridge:
                bridge.bind((src, 0))
                bridge.listen(1)
                port = bridge.getsockname()[1]
                cmd = ["adb", "-d", "shell", "am", "instrument", "-w", "-e", "bridge", str(port),
                       "-e", "source", src, "-e", "mode", mode, "-e", "outage", str(int(outage)), RUNNER]
                with sp.Popen(cmd, stdout=sp.PIPE, stderr=sp.STDOUT, text=True) as runner:
                    try:
                        deadline = time.monotonic()+10
                        bridge.settimeout(0.35)
                        while time.monotonic()<deadline and runner.poll() is None:
                            try:
                                conn, peer = bridge.accept()
                            except socket.timeout:
                                continue
                            with conn:
                                if peer[0] != address:
                                    continue
                                conn.sendall(line)
                            bridge.close()
                            response = adb("shell", "am", "start", "-W", "--activity-exclude-from-recents",
                                           "-n", PACKAGE + "/.Preview")
                            print("Preview window opened" if "Status: ok" in response else response, flush=True)
                            break
                        else:
                            print("No invitation request from the test app", flush=True)
                        output = runner.communicate(timeout=98)[0]
                        (result / "android.txt").write_text(output)
                        print(output[-1750:], flush=True)
                    finally:
                        if runner.poll() is None:
                            runner.terminate()
                            adb("shell", "am", "force-stop", PACKAGE)
            if "PROBE DONE" not in output and mac.poll() is None:
                time.sleep(1)
                if mac.poll() is None:
                    mac.terminate()
            report = mac.communicate(timeout=9)[0].decode()
            (result / "mac.txt").write_text(report)
            print("\n".join(l.replace("type=four_h","type=三指横滑").replace("type=four_v","type=三指纵滑")
                            for l in report.splitlines()
                            if l.startswith(("GROUP ", "SESSION ", "OUTAGE ", "BURST ")) or "moves_after_31s=" in l))
            if "PROBE DONE" not in output or mac.returncode != 0:
                sys.exit("Incomplete run")
            verify(report, output, mode, outage, burst)
        finally:
            if mac.poll() is None:
                mac.terminate()
            if standby and "PROBE DONE" in output:
                adb("shell", "am", "start", "-n", PACKAGE + "/dev.leo.touchlab.ProbeStandby")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--model", required=True)
    cli.add_argument("sample", type=Path, help="synthetic sample produced by DeskCaptureTest")
    cli.add_argument("--mode", choices=["normal","edge","stress"], default="normal",
                     help="普通模式每组 10 笔。stress 包括 36 秒长拖、短拖、双指滚动和三指横滑。edge 检查滚动后补第三指。")
    cli.add_argument("--outage", action="store_true",
                     help="simulate 1.65 s of bidirectional packet loss before gestures")
    cli.add_argument("--burst", action="store_true",
                     help="omit three consecutive first-frame packets and require a verified repair before continuing")
    cli.add_argument("--standby", action="store_true")
    cli.add_argument("--pause", action="store_true")
    args = cli.parse_args()
    if args.burst and args.outage:
        cli.error("Test burst repair and bidirectional outage separately")
    main(args.model, args.sample.resolve(strict=True), args.mode, args.standby, args.pause, args.outage, args.burst)
