"""Run a single, explicitly started 443 trial. Never approve a peer or send input."""
import argparse
import json
import os
from pathlib import Path
import queue
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

from pad_report import RELAY_RECORD, summarize
from pad_sampler import PadSampler

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
MESSAGE = {
    "relay-service": "北京专用转发服务已启动。",
    "udp-listening": "自管 UDP 中继已就绪。配对后按实际收包确认线路。",
    "pad-tls-ok": "Pad 所在网络已通过 TLS 预检，正在准备配对。",
    "pad-tls-retry": "Pad 所在网络首次 TLS 预检未通过，正在复查。",
    "pad-tls-failed": "Pad 所在网络未通过 TLS 预检，本轮不生成配对码。",
    "stun-configured": "已配置 Cloudflare STUN。连接后按实际收包判断线路。",
    "stun-unavailable": "未取得可用的 STUN 地址，保留本地直连和中继。",
    "registered": "请在 Pad 扫描本次二维码，并请求连接。",
    "enrollment-expired": "本轮剩余时间不足以完成扫码，请重新打开测试入口。",
    "requested": "请在 Mac 核对设备并允许连接。",
    "grant-confirm": "Mac 已提交授权选择，正在检查权限与共享范围。",
    "grant-scope-changed": "显示器已变化，请在 Mac 重新选择本次共享范围。",
    "approved": "Mac 已批准本次连接，请在 Pad 选择要显示的屏幕。",
    "first-frame-ack": "已收到组帧回执，等待 Pad 确认实际显示。",
    "live-on": "Mac 已允许控制，请等待 Pad 显示共享桌面。",
    "live-permission": "控制权限未通过。请查看 Mac 的权限提示。",
    "live-blocked": "请先抬手，确认 Mac 已解锁，再试开启实测。",
    "live-unavailable": "Mac 控制初始化失败。请查看窗口内的提示。",
    "preview": "Mac 已返回预演。",
}

# The launcher also prints diagnostics. Persist only the fixed events emitted
# by LiveMesh and the six-counter telemetry records, never arbitrary words.
_PHASES = set(MESSAGE) | {
    "enrollment-issued", "host-terminating", "host-inactive",
    "session-hello", "session-screens", "session-target", "session-rendered", "session-ready",
    "session-control-held", "session-control-restored",
    "session-focus", "session-edited", "session-rejected", "session-swipe-started", "session-swipe-ok", "session-swipe-disabled",
    "session-swipe-up", "session-swipe-down",
    "focus-missing", "focus-process", "focus-geometry",
    "focus-no-window", "focus-no-match", "focus-unsupported", "focus-invalid", "focus-expired",
    "session-keyboard-request", "session-keyboard-granted",
    "session-keyboard-resume", "session-keyboard-restored",
    "ready", "closed", "video-subscribed", "share-approved", "capture-started",
    "share-unavailable", "share-permission", "capture-failed", "first-frame-sent",
    "video-paused", "video-resumed", "share-ended", "close-peer-bye",
    "close-timeout", "close-local", "close-lock", "close-helper", "error invalid",
    "error registration", "error nopeer", "error path", "error channel", "error io",
}


_WAN = {
    'WAN_TLS\n': 'wan-tls',
    'WAN_REQUEST key\n': 'wan-request-key',
    'WAN_REQUEST control\n': 'wan-request-control',
    'WAN_UPGRADE control\n': 'wan-upgrade-control',
    'WAN_UPGRADE derp\n': 'wan-upgrade-derp',
}


def phases(stream, events):
    for line in stream:
        if line in _WAN:
            events.put((time.monotonic(), _WAN[line]))
            continue
        if not line.startswith("TL_PHASE ") or not line.endswith("\n"):
            continue
        value = line[9:-1]
        if (value in _PHASES
                or re.fullmatch(r"mac-udp [0-9]{1,12} [0-9]{1,12} [01]", value)
                or re.fullmatch(r"mac-route(?: [0-9]{1,12}){6}", value)
                or re.fullmatch(r"mac-p2p(?: [0-9]{1,12}){5} [012]", value)
                or re.fullmatch(r"mac-traffic(?: [0-9]{1,12}){3}", value)
                or re.fullmatch(r"relay-bps [1-9][0-9]{6,7}", value)
                or re.fullmatch(r"udp-edge(?: [0-9]{1,12}){12}", value)
                or re.fullmatch(r"udp-flow(?: [0-9]{1,12}){7}", value)
                or re.fullmatch(r"mac-discovery [01] [01]", value)
                or re.fullmatch(r"app-ready screen-(?:ok|unconfirmed) control-(?:ok|unconfirmed)", value)
                or re.fullmatch(RELAY_RECORD, value)):
            events.put((time.monotonic(), value))


def stop(process):
    if process is not None and process.poll() is None:
        process.terminate()
        process.wait(timeout=15)


def measure(folder, tunnel, sampler, motion, fixture=None):
    events = queue.Queue()
    reader = threading.Thread(target=phases, args=(tunnel.stdout, events), daemon=True)
    reader.start()
    deadline = time.monotonic() + 300
    approved = saw_first = registered = False
    bar = start_after = fixture_process = None
    with (folder/'phases.log').open('x') as log, (folder/'samples.jsonl').open('x') as data:
        try:
            while True:
                running = tunnel.poll() is None
                if not running:
                    reader.join(timeout=1)
                while not events.empty():
                    stamp, value = events.get_nowait()
                    print(f"{stamp:.4f} TL_PHASE {value}", file=log, flush=True)
                    phase = value.split()[0]
                    if phase == 'app-ready':
                        # A join begun in the final second may still be in flight.
                        deadline = stamp + 300 + 18
                        print("请在 5 分钟内点 Mac 触界的「发起连接」。")
                        if "control-ok" not in value:
                            print("Mac 控制预检未通过，请核对触界权限。")
                    if phase == 'live-on' and motion is None:
                        print("Mac 已允许控制。本轮无运动条，等待 Pad 选屏并确认首帧。")
                    elif phase in MESSAGE:
                        print(MESSAGE[phase])
                    if phase == 'registered':
                        registered = True
                    if phase == 'error':
                        print("本轮组网未完成，请核对触界窗口中的提示。")
                        return
                    if phase == 'approved':
                        approved = True
                    if phase == 'first-frame-ack':
                        saw_first = True
                    if phase in ('closed', 'share-ended') or phase.startswith('close-'):
                        return
                if not running:
                    if not registered:
                        print("本次没有完成注册。请检查网络，并确认启动前已退出普通版触界。")
                    return
                if not registered and time.monotonic() >= deadline:
                    print("本轮未完成注册，关闭临时入口。")
                    return
                if not approved:
                    time.sleep(.2)
                    continue
                if fixture is not None and fixture_process is None:
                    # Wait until the local permission window has gone away. Under
                    # Stage Manager, opening the fixture earlier can hide both fields.
                    fixture_process = subprocess.Popen([fixture], stdout=subprocess.DEVNULL,
                                                       stderr=subprocess.DEVNULL)
                    print("已打开临时输入窗口。请在 Pad 切换屏幕，分别输入「北京」和「上海」，只用示例文字。")
                sample = sampler.sample()
                print(json.dumps(sample, ensure_ascii=False), file=data, flush=True)
                now = time.monotonic()
                displayed = saw_first and re.search(r'提交显示 [1-9]', sample['counts'])
                if bar is None and not displayed:
                    start_after = None
                if motion is not None and bar is None and displayed:
                    if start_after is None:
                        start_after = now + 2
                    if now >= start_after:
                        print("内屏运动条开始，约 42 秒。请保持画面不动。")
                        with (folder/'motion.log').open('x') as out:
                            bar = subprocess.Popen([motion], stdout=out)
                if bar is not None and bar.poll() is not None and start_after is not None:
                    start_after = None
                    print("运动条已结束。" if bar.returncode == 0 else "运动条异常退出。")
                    print("先测试单指移动。多屏请先在 Mac 验证目标屏的三指横滑，再连续切换桌面。完成后点菜单栏「停止」。")
                time.sleep(max(.05, .74 - (now - sample['begin'])))
        finally:
            stop(fixture_process)
            stop(bar)


def run(auto=False, server=None, port=443, udp=False, gestures_only=False, input_check=False):
    if udp and not server:
        raise RuntimeError("UDP 中继仅支持自管入口。")
    if (server and not auto) or (not server and port!=443):
        raise RuntimeError("自管入口需要自动选路和服务器配置。")
    os.umask(0o077)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.default_int_handler)
    sampler = PadSampler()
    sampler.check()
    if subprocess.run(['pgrep', '-x', 'TouchLab'], stdout=subprocess.DEVNULL).returncode == 0:
        raise RuntimeError("请先退出 Mac 触界，再双击测试入口。")
    base = ROOT/'.build/mesh/pad-runs'
    base.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(dir=base, prefix=time.strftime('%Y%m%d-%H%M%S-')))
    with tempfile.TemporaryDirectory() as temp:
        motion = None if gestures_only or input_check else Path(temp)/'motion'
        fixture = None
        if input_check:
            fixture = Path(temp)/'TargetFocusFixture'
            subprocess.run(['xcrun', 'swiftc', '-parse-as-library', ROOT/'mac/Tests/TargetFocusFixture.swift',
                            '-o', fixture], check=True, cwd=ROOT)
            (folder/'input-check').touch()
        if motion is not None:
            subprocess.run(['swiftc', str(HERE/'PadMotion.swift'), '-o', str(motion)], check=True)
        else:
            (folder/'gestures-only').touch()
        print("记录目录", folder)
        command = [sys.executable, '-B', str(HERE/'tunnel.py'), '--app']
        if auto:
            command.extend(['--auto','--pad-preflight'])
        if server:
            command.extend(['--server',server,'--server-port',str(port)])
        if udp:
            command.append('--udp')
        tunnel = subprocess.Popen(command,
                                  cwd=ROOT, stdout=subprocess.PIPE, text=True, start_new_session=True)
        try:
            measure(folder, tunnel, sampler, motion, fixture)
        finally:
            stop(tunnel)
            report = summarize(folder)
            (folder/'报告.txt').write_text(report+'\n', encoding='utf-8')
            print(report)


def main(argv=None):
    try:
        cli=argparse.ArgumentParser(description=__doc__)
        cli.add_argument('--auto',action='store_true',help='使用 Cloudflare STUN 尝试直连，失败时自动回退中继')
        cli.add_argument('--server')
        cli.add_argument('--server-port',dest='port',type=int,default=443)
        cli.add_argument('--udp',action='store_true')
        mode = cli.add_mutually_exclusive_group()
        mode.add_argument('--gestures-only',action='store_true',help="跳过运动条")
        mode.add_argument('--input-check',action='store_true',help="Mac 允许共享后在各屏显示临时输入测试窗口，跳过运动条")
        run(**vars(cli.parse_args(argv)))
    except KeyboardInterrupt:
        sys.exit(130)
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))


if __name__ == '__main__':
    main()
