#!/usr/bin/env python3
"""Run the two Android/Mac paths with no production accounts or desktop access."""
import argparse
from contextlib import contextmanager, nullcontext
import ipaddress
from pathlib import Path
import os
import re
import runpy
import select
import socket
import subprocess as sp
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT/'.build'/'mesh'
HOST = BASE/'device-host'
legacy = runpy.run_path(str(ROOT/'tools/android/run-device-test.py'))
PACKAGE, RUNNER = legacy['PACKAGE'], legacy['RUNNER']


def adb(*cmd):
    return sp.check_output(['adb','-d',*cmd], timeout=12, text=True).strip()


@contextmanager
def reverse(port):
    # Dedicated loopback control/bootstrap only. Never forward UDP, DERP or
    # remove unrelated mappings. Abort on a collision instead of replacing it.
    endpoint = 'tcp:'+str(port)
    adb('reverse','--no-rebind',endpoint,endpoint)
    try:
        yield
    finally:
        adb('reverse','--remove',endpoint)


def check_path(report,side,mode):
    counters = re.findall(side+r'_MESH direct=(\d+) relay=(\d+) other=(\d+)', report)
    if not counters:
        sys.exit(side+' missing path metrics')
    direct,relay,other = map(int,counters[-1])
    print(side, 'direct',direct,'relay',relay,'other',other,flush=True)
    wanted,wrong = (direct,relay) if mode=='direct' else (relay,direct)
    if mode=='auto':
        if direct+relay<1000 or other: sys.exit('Unexpected route on '+side)
        return
    if wanted < 1000 or wrong or other:
        sys.exit('Unexpected or mixed transport on '+side)


def test_phone(invite,network=False,stream=False):
    with socket.socket() as bridge:
        bridge.bind(('127.0.0.1',0))
        bridge.listen(1)
        bridge.settimeout(12)
        p = bridge.getsockname()[1]
        with reverse(p):
            cmd = ['adb','-d','shell','am','instrument','-w','-e','bridge',str(p),
                   '-e','source','127.0.0.1','-e','mode','normal','-e','outage','0',
                   '-e','network','true' if network else 'false',
                   '-e','stream','true' if stream else 'false',RUNNER]
            with sp.Popen(cmd, stdout=sp.PIPE, stderr=sp.STDOUT, text=True) as test:
                try:
                    conn,_ = bridge.accept()
                    with conn:
                        conn.sendall(invite)
                    bridge.close()
                    if network or stream:
                        return test.communicate(timeout=120)[0]
                    response = adb('shell','am','start','-W','--activity-exclude-from-recents',
                                   '-n',PACKAGE+'/.Preview')
                    if 'Status: ok' not in response:
                        sys.exit('Android preview did not start')
                    print('Redmi preview started',flush=True)
                    return test.communicate(timeout=185)[0]
                finally:
                    if test.poll() is None:
                        test.terminate()
                        adb('shell','am','force-stop',PACKAGE)


def child(result,interactive,network,stream,baseline,original,large_first=False):
    settings = Path(os.environ['TOUCHLAB_MESH_FILE']).read_text().strip().split()
    mode,control,mac,pad,_,key = settings[:6]
    endpoint=mode.startswith('wan-')
    path=mode.removeprefix('wan-')
    with nullcontext() if endpoint else reverse(int(control)):
        if network:
            from roundtrip import run
            if not endpoint: sys.exit('Need TLS endpoint for network-only mode')
            result.mkdir(mode=0o700)
            report,output=run(settings,test_phone)
            for value in settings[4:6]:
                output=output.replace(value,'[redacted]')
            (result/'mac.txt').write_text(report)
            (result/'android.txt').write_text(output)
            if 'NET_DONE control=10 video=10' not in output or 'PACKETS control=10 video=10' not in report:
                print(report,output[-460:],flush=True)
                sys.exit('Network probe incomplete')
            check_path(report,'MAC',path)
            check_path(output,'PAD',path)
            print(path,'PASS · 10 control + 10 video round trips',flush=True)
            return
        if interactive:
            app = Path.home()/'Applications/TouchLab.app/Contents/MacOS/TouchLab'
            if sp.run(['pgrep','-x','TouchLab'],stdout=sp.DEVNULL).returncode==0:
                sys.exit('请先退出已打开的触界，再启动组网会话')
            if not (app.parents[1]/'Helpers/touchmesh').is_file():
                sys.exit('请先安装带网络模块的 Mac 版触界')
            import asyncio
            from mac_app import launch
            sys.exit(asyncio.run(launch(app,os.environ)))
        result.mkdir(mode=0o700)
        env=dict(os.environ,TOUCHLAB_MESH_BIN=str(BASE/'touchmesh-mac'))
        probe=HOST/('host-base23' if baseline else 'device-probe')
        sample=HOST/('relay.h264' if stream else 'synthetic.h264')
        if baseline or original:
            sample=HOST/'sample-base23.h264'
            if original and not sample.exists():sample=HOST/'synthetic.h264'
        if stream and not (baseline or original):env['TOUCHLAB_RELAY_SAMPLE']='1'
        if large_first:
            # Rotate the loop at a complete IDR. No new bytes or artificial
            # padding, and the retry path starts with the same large picture.
            aud=bytes.fromhex('0000000109f0')
            units=sample.read_bytes().split(aud)
            if units.pop(0):sys.exit('Unexpected synthetic sample header')
            start=max((i for i,u in enumerate(units) if len(u)>4 and u[4]&31==7),
                      key=lambda i:len(units[i]))
            print('First synthetic IDR bytes',len(units[start]),flush=True)
            sample=result/'large-first.h264'
            sample.write_bytes(aud+aud.join(units[start:]+units[:start]))
        with sp.Popen([probe,sample,'mesh' if endpoint else pad],
                      env=env,stdout=sp.PIPE,stderr=sp.STDOUT) as host:
            try:
                if not select.select([host.stdout],[],[],42)[0]:
                    sys.exit('Mac invitation timed out')
                invite = host.stdout.readline(512)
                protocol='TL4' if len(settings)==7 else 'TL3' if endpoint else 'TL2'
                prefix = f'{protocol}|{mode}|{control}|{mac}|{pad}|{key}|'.encode()
                if protocol=='TL4':prefix+=settings[6].encode()+b'|'
                if not invite.startswith(prefix) or not re.fullmatch(rb'[0-9a-f]{32}\n',invite[len(prefix):]):
                    sys.exit('Mac did not issue expected invitation')
                def redact(s):
                    for token in [*settings[4:6],invite[len(prefix):].strip().decode()]:
                        s=s.replace(token,'[redacted]')
                    return s
                output=redact(test_phone(invite,stream=stream))
                (result/'android.txt').write_text(output)
                if 'PROBE DONE' not in output and host.poll() is None:
                    time.sleep(1)
                    if host.poll() is None: host.terminate()
                try:
                    raw=host.communicate(timeout=12)[0]
                except sp.TimeoutExpired:
                    host.kill()
                    raw=host.communicate()[0]
                    print('Mac probe timed out during shutdown',flush=True)
                report=redact(raw.decode(errors='replace'))
                (result/'mac.txt').write_text(report)
                if stream:
                    print(output[-2050:],report[-630:],flush=True)
                    done=re.search(r'STREAM_DONE frames=(\d+) keys=(\d+) span_ms=(\d+)',output)
                    if (not done or min(int(done[1]),int(done[2]))==0 or int(done[3])<15000
                            or 'invalid=0 ' not in output or 'PROBE DONE' not in output or host.returncode
                            or 'SESSION status=peer_closed' not in report):
                        sys.exit('Stream trial incomplete')
                    check_path(report,'MAC',path)
                    check_path(output,'PAD',path)
                    print('H264 stream PASS',flush=True)
                    return
                if 'PROBE DONE' not in output or host.returncode!=0:
                    print(output[-680:],report[-280:],flush=True)
                    sys.exit('Incomplete run')
                legacy['verify'](report,output,'normal',False)
                check_path(report,'MAC',path)
                check_path(output,'PAD',path)
                shown=re.search(r'提交显示 (\d+) 帧',output)
                if not shown or int(shown[1])<1: sys.exit('Missing video output')
                print(mode,'PASS · 30 gestures · submitted frames',shown[1],flush=True)
            finally:
                if host.poll() is None: host.terminate()


def main():
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--model',required=True)
    cli.add_argument('--path',choices=('direct','relay','auto','both'),default='both')
    cli.add_argument('--interface',default='en0')
    cli.add_argument('--interactive',action='store_true',help='launch signed TouchLab, pair manually')
    cli.add_argument('--network',action='store_true',help='no UI, two-channel payloads only')
    cli.add_argument('--usb-control',action='store_true',help='old TL2 lab control via USB')
    cli.add_argument('--stream',action='store_true',help=argparse.SUPPRESS)
    cli.add_argument('--original',action='store_true',help=argparse.SUPPRESS)
    cli.add_argument('--baseline',action='store_true',help=argparse.SUPPRESS)
    cli.add_argument('--large-first',action='store_true',help=argparse.SUPPRESS)
    cli.add_argument('--child',type=Path,help=argparse.SUPPRESS)
    args=cli.parse_args()
    if args.child:
        return child(args.child,args.interactive,args.network,args.stream,args.baseline,args.original,args.large_first)
    if args.network and (args.interactive or args.usb_control):cli.error('network probe requires independent TLS mode')
    if args.usb_control and args.path=='auto':cli.error('auto requires TLS mode')
    if args.interactive and args.path=='both':cli.error('choose one path for manual pairing')
    if adb('shell','getprop','ro.product.model')!=args.model: sys.exit('USB model mismatch')
    target=Path(tempfile.mkdtemp(prefix='device-',dir=BASE))
    print('Output',target.relative_to(ROOT),flush=True)
    for mode in (('direct','relay') if args.path=='both' else [args.path]):
        if args.interactive or args.network:
            ip=adb('shell','ip','-o','-4','addr','show','wlan0')
            pad=str(ipaddress.ip_interface(ip.split(' inet ')[1].split()[0]).ip)
        else:
            pad=legacy['phone'](args.model)
            lock=adb('shell','dumpsys window policy | grep -m1 -E "showing=|mShowingLockscreen="')
            if 'true' in lock: sys.exit('请先解锁 Redmi')
        mac=sp.check_output(['/usr/sbin/ipconfig','getifaddr',args.interface],text=True).strip()
        cmd=[sys.executable,'-B',ROOT/'tools/mesh/headscale.py','--device' if args.usb_control else '--endpoint',mac,pad,mode,
             '--',sys.executable,'-B',Path(__file__).resolve(),'--model',args.model,'--child',target/mode]
        if args.interactive:cmd.append('--interactive')
        if args.network:cmd.append('--network')
        rc=sp.call(cmd,cwd=ROOT)
        if rc:sys.exit(rc)


if __name__=='__main__':
    main()
