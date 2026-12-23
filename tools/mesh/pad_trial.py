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
    "udp-listening": "自管 UDP 中继已就绪。配对后按实际收包确认线路。",
    "pad-tls-ok": "Pad 所在网络已通过 TLS 预检，正在准备配对。",
    "pad-tls-retry": "Pad 所在网络首次 TLS 预检未通过，正在复查。",
    "pad-tls-failed": "Pad 所在网络未通过 TLS 预检，本轮不生成配对码。",
    "stun-configured": "已配置 Cloudflare STUN。连接后按实际收包判断线路。",
    "stun-unavailable": "未取得可用的 STUN 地址，保留本地直连和中继。",
    "registered": "请在 Pad 扫描本次二维码，并请求连接。",
    "requested": "请在 Mac 核对设备并允许连接。",
    "approved": "请在 Mac 选择内屏并确认共享，Pad 横屏保持匀速。",
    "first-frame-ack": "首帧已确认。请在平板联调页点「开启实测 → 确认开启」。",
    "live-on": "Mac 已开启实测。请等运动条消失后再滑动。",
    "live-permission": "控制权限未通过。请查看 Mac 的权限提示。",
    "live-blocked": "请先抬手，确认 Mac 已解锁，再试开启实测。",
    "live-unavailable": "Mac 控制初始化失败。请查看窗口内的提示。",
    "preview": "Mac 已返回预演。",
}

# The launcher also prints diagnostics. Persist only the fixed events emitted
# by LiveMesh and the six-counter telemetry records, never arbitrary words.
_PHASES = set(MESSAGE) | {
    "ready", "closed", "video-subscribed", "share-approved", "capture-started",
    "share-unavailable", "share-permission", "capture-failed", "first-frame-sent",
    "video-paused", "video-resumed", "share-ended", "close-peer-bye",
    "close-timeout", "close-local", "close-lock", "close-helper", "error invalid",
    "error registration", "error nopeer", "error path", "error channel", "error io",
}


def phases(stream, events):
    for line in stream:
        if not line.startswith("TL_PHASE ") or not line.endswith("\n"):
            continue
        value = line[9:-1]
        if (value in _PHASES
                or re.fullmatch(r"mac-udp [0-9]{1,12} [0-9]{1,12} [01]", value)
                or re.fullmatch(r"udp-flow(?: [0-9]{1,12}){7}", value)
                or re.fullmatch(r"mac-discovery [01] [01]", value)
                or re.fullmatch(r"app-ready screen-(?:ok|unconfirmed) control-(?:ok|unconfirmed)", value)
                or re.fullmatch(RELAY_RECORD, value)):
            events.put((time.monotonic(), value))


def stop(process):
    if process is not None and process.poll() is None:
        process.terminate()
        process.wait(timeout=15)


def measure(folder, tunnel, sampler, motion):
    events = queue.Queue()
    reader = threading.Thread(target=phases, args=(tunnel.stdout, events), daemon=True)
    reader.start()
    deadline = time.monotonic() + 300
    approved = saw_first = registered = False
    bar = start_after = None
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
                        deadline = stamp + 300
                        print("请在 5 分钟内点「平板联调 → 开始配对」。")
                        if "control-ok" not in value:
                            print("Mac 控制预检未通过，请核对触界权限。")
                    if phase in MESSAGE:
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
                sample = sampler.sample()
                print(json.dumps(sample, ensure_ascii=False), file=data, flush=True)
                now = time.monotonic()
                displayed = saw_first and re.search(r'提交显示 [1-9]', sample['counts'])
                if bar is None and not displayed:
                    start_after = None
                if bar is None and displayed:
                    if start_after is None:
                        start_after = now + 2
                    if now >= start_after:
                        print("内屏运动条开始，约 42 秒。请保持画面不动。")
                        with (folder/'motion.log').open('x') as out:
                            bar = subprocess.Popen([motion], stdout=out)
                if bar is not None and bar.poll() is not None and start_after is not None:
                    start_after = None
                    print("运动条已结束。" if bar.returncode == 0 else "运动条异常退出。")
                    print("确认 Pad 显示实测，单指移动 10 秒、三指持续往返 10 秒，再正常切屏几次。请保持连接，记录完成后点「停止联调」。")
                time.sleep(max(.05, .74 - (now - sample['begin'])))
        finally:
            stop(bar)


def run(auto=False, server=None, port=443, udp=False):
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
        motion = Path(temp)/'motion'
        subprocess.run(['swiftc', str(HERE/'PadMotion.swift'), '-o', str(motion)], check=True)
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
            measure(folder, tunnel, sampler, motion)
        finally:
            stop(tunnel)
            report = summarize(folder)
            (folder/'报告.txt').write_text(report+'\n', encoding='utf-8')
            print(report)


if __name__ == '__main__':
    try:
        cli=argparse.ArgumentParser(description=__doc__)
        cli.add_argument('--auto',action='store_true',help='使用 Cloudflare STUN 尝试直连，失败时自动回退中继')
        cli.add_argument('--server')
        cli.add_argument('--server-port',type=int,default=443)
        cli.add_argument('--udp',action='store_true')
        args=cli.parse_args()
        run(args.auto,args.server,args.server_port,args.udp)
    except KeyboardInterrupt:
        sys.exit(130)
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
