#!/usr/bin/env python3
"""Explicit one-session Pinggy TLS relay. No changes to servers or OS settings."""
import argparse
import asyncio
import hmac
import ipaddress
import os
from pathlib import Path
import re
import secrets
import shlex
import signal
import socket
import subprocess
import sys
import tempfile

from headscale import LOOP, binary, run, stop, pump

ROOT=Path(__file__).resolve().parents[2]
# Published at https://pinggy.io/ (FAQ). Fail closed if the service rotates keys.
PIN='SHA256:nFd5rfJMGuZXvfeRzJ/BtT3TfksAxTWMajcrHRcI7AM'


async def connect(home,port,use_proxy=False,use_tls=False):
    keycheck=home/'verify-key'
    keycheck.write_text('#!/bin/sh\n'+
        'if [ "$1" = HOSTNAME ] && [ "$2" = "[free.pinggy.io]:443" ] && [ "$3" = ssh-rsa ] && [ "$4" = "'+PIN+'" ]; then\n'+
        "  printf '%s %s %s\\n' \"$2\" \"$3\" \"$5\"\nfi\n")
    keycheck.chmod(0o700)
    options=['BatchMode=yes','ConnectTimeout=10','PreferredAuthentications=none',
             'PubkeyAuthentication=no','IdentityAgent=none','IdentitiesOnly=yes',
             'UserKnownHostsFile=/dev/null','GlobalKnownHostsFile=/dev/null',
             'StrictHostKeyChecking=yes','HostKeyAlgorithms=rsa-sha2-512,rsa-sha2-256',
             'KnownHostsCommand='+str(keycheck)+' %I %H %t %f %K',
             'ExitOnForwardFailure=yes','ServerAliveInterval=10','ServerAliveCountMax=3']
    if use_proxy:
        options.append('ProxyCommand=/usr/bin/nc -X connect -x 127.0.0.1:7897 %h %p')
    ssh=await asyncio.create_subprocess_exec('/usr/bin/ssh','-F','/dev/null','-p','443','-T',
        *['-o'+item for item in options],'-R0:127.0.0.1:'+str(port),'tls@free.pinggy.io' if use_tls else 'tcp@free.pinggy.io',
        start_new_session=True,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,
        env={'HOME':str(home),'PATH':'/usr/bin:/bin','LANG':'C'})
    data=b''
    try:
        while len(data)<32000:
            chunk=await asyncio.wait_for(ssh.stdout.read(1024),15)
            if not chunk: break
            data+=chunk
            if use_tls:
                found=re.search(rb'tls://([a-zA-Z0-9.-]+)(?=[^a-zA-Z0-9.-])',data)
            else:
                found=re.search(rb'tcp://([a-zA-Z0-9.-]+):([0-9]{2,5})(?=[^0-9])',data)
            if not found:continue
            host=found[1].decode().lower()
            if not host.endswith(('.pinggy-free.link','.pinggy.link','.pinggy.io','.pinggy.online','.pinggy.site')):
                raise RuntimeError('unexpected tunnel hostname suffix '+'.'.join(host.split('.')[-2:]))
            addr=socket.gethostbyname(host)
            if not ipaddress.IPv4Address(addr).is_global:raise RuntimeError('unexpected tunnel address')
            print('Pinggy host key verified, temporary TCP entry ready',flush=True)
            if use_tls:return ssh,(addr,443),host
            return ssh,(addr,int(found[2]))
        raise RuntimeError('tunnel did not return a TCP endpoint')
    except BaseException:
        await stop(ssh)
        print('SSH diagnostics:',[m for m in ['Host key verification failed','Permission denied',
              'Connection closed','timed out','forwarding failed','Connection refused','tcp://','tls://','https://','Allocated port']
              if m.encode() in data],flush=True)
        raise


async def local_origin(reader,writer,entry,local_port):
    """Allow exactly one CONNECT destination. TLS still verifies the same leaf."""
    sockets=[writer]
    tasks=[]
    try:
        header=await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'),3)
        target=f'CONNECT {entry[0]}:{entry[1]} HTTP/1.1'.encode()
        if header.partition(b'\r\n')[0]!=target:return
        peer,output=await asyncio.open_connection(LOOP,local_port)
        sockets.append(output)
        writer.write(b'HTTP/1.1 200 Connection established\r\n\r\n')
        await writer.drain()
        print('MAC_LOCAL_DERP established',flush=True)
        tasks=[asyncio.create_task(pump(reader,output)),asyncio.create_task(pump(peer,writer))]
        await asyncio.wait(tasks,return_when=asyncio.FIRST_COMPLETED)
    except (OSError,TimeoutError,asyncio.IncompleteReadError,asyncio.LimitOverrunError):
        pass
    finally:
        for s in sockets:s.close()
        for task in tasks:task.cancel()
        await asyncio.gather(*tasks,return_exceptions=True)


def relay_address(target, port):
    if not re.fullmatch(r'[a-z_][a-z0-9_-]{0,31}@[0-9.]{7,15}', target):
        raise RuntimeError('need user@public-IPv4')
    try:
        ip=ipaddress.IPv4Address(target.split('@')[1])
    except ValueError:
        raise RuntimeError('invalid relay address') from None
    if not ip.is_global or ip.is_multicast or (port!=443 and not 1024<=port<=65535):
        raise RuntimeError('invalid relay address or port')
    return str(ip),port


def relay_keys(host, pad, fingerprint):
    """Only derived, one-session relay keys cross the SSH control pipe."""
    if host == pad or not re.fullmatch('[0-9a-f]{64}',fingerprint):
        raise RuntimeError('无效的中继会话')
    context=b'touchlab/udp/v1/'+fingerprint.encode('ascii')
    return b' '.join(hmac.digest(k.encode('ascii'),context,'sha256').hex().encode('ascii')
                    for k in (host,pad))+b'\n'


def ssh_options(target):
    relay_address(target, 443)
    # Copy only local key *paths* from the target's existing SSH profile.
    # Ignore any unrelated port forwards, agents, commands and multiplexers.
    profile=subprocess.check_output(['/usr/bin/ssh','-G',target],text=True,stderr=subprocess.DEVNULL,timeout=5)
    identities=[]
    for line in profile.splitlines():
        if line.startswith('identityfile '):
            path=Path(line.split(' ',1)[1]).expanduser()
            if path.is_absolute() and path.is_file():
                identities.extend(['-i',str(path)])
    return ['-F','/dev/null',*identities,'-T','-oBatchMode=yes','-oStrictHostKeyChecking=yes',
          '-oUpdateHostKeys=no','-oConnectTimeout=8','-oForwardAgent=no',
          '-oServerAliveInterval=10','-oServerAliveCountMax=3','-oExitOnForwardFailure=yes']


# Only the fixed local socket is reachable. Data-plane handling is in an
# unprivileged service. Closing SSH also closes its one-session lease.
BRIDGE = """import os,select,socket,sys
with socket.socket(socket.AF_UNIX) as control:
    control.connect('/run/touchlab-relay.sock')
    control.sendall((' '.join(sys.argv[1:])+'\\n').encode('ascii'))
    while True:
        for src in select.select([0,control],[],[])[0]:
            data=os.read(0,256) if src==0 else control.recv(4096)
            if not data:
                sys.exit(0)
            if src==0:
                control.sendall(data)
            else:
                sys.stdout.buffer.write(data)
"""


def relay_command(port, backend, lifetime, udp, required):
    if required and (port != 443 or not udp or lifetime not in (115, 900)):
        raise RuntimeError('专用中继仅支持 UDP/TLS 443 会话')
    connect=f'exec /usr/bin/python3 -I -B -u -c {shlex.quote(BRIDGE)} {backend} {lifetime}'
    if required:
        return connect
    code=(ROOT/'tools/mesh/relay_listener.py').read_text()
    fallback=f'exec /usr/bin/python3 -I -B -u -c {shlex.quote(code)} {port} {backend} {lifetime}'
    if udp:
        fallback+=' udp'
    if udp and port == 443 and lifetime in (115, 900):
        return f'if test -S /run/touchlab-relay.sock; then {connect}; else {fallback}; fi'
    return fallback


async def own_relay(target, port, local, lifetime, udp=False):
    entry=relay_address(target,port)
    backend=49152+secrets.randbelow(16384)
    if backend==port:
        backend=49152 if backend!=49152 else 49153
    required=os.environ.get('TOUCHLAB_RELAY_SERVICE')=='1'
    command=relay_command(port, backend, lifetime, udp, required)
    args=[*ssh_options(target),'-R',f'127.0.0.1:{backend}:127.0.0.1:{local}',target,command]
    ssh=await asyncio.create_subprocess_exec('/usr/bin/ssh',*args,start_new_session=True,
            stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
    try:
        status=await asyncio.wait_for(ssh.stdout.readline(),14)
        if status==b'TLS_SERVICE_READY\n':
            print('TL_PHASE relay-service',flush=True)
        elif required or status!=b'TLS_LISTENER_READY\n':
            raise RuntimeError('自管入口未就绪，请核对 SSH 身份和端口占用。')
        return ssh,entry,'ip'
    except BaseException:
        await stop(ssh)
        raise


def relay_video_budget(target, port, profile=ROOT/'.build/mesh/relay-video-bps'):
    if port != 443 or not target or profile.is_symlink() or not profile.is_file():
        return None
    fields = profile.read_text().strip().split()
    if len(fields) != 2 or fields[0] != target or not re.fullmatch('[1-9][0-9]{6,7}', fields[1]):
        return None
    return int(fields[1]) if int(fields[1]) <= 30_000_000 else None


def pad_check_command(server):
    # The trial child gets a clean environment. Forward the opt-in only
    # for a self-hosted endpoint, with or without the optional UDP relay.
    command=[sys.executable,'-B',ROOT/'tools/mesh/pad_network.py']
    option={'1':'--burst','6mbps':'--burst-6mbps'}.get(os.environ.get('TOUCHLAB_PAD_BURST'))
    if server and option:
        command.append(option)
    return command


async def main(args):
    loop=asyncio.get_running_loop()
    current=asyncio.current_task()
    for sig in (signal.SIGINT,signal.SIGTERM,signal.SIGHUP):
        loop.add_signal_handler(sig,current.cancel)
    if args.stream and args.random_port: raise RuntimeError("stream trials require TL4")
    if args.pad_preflight and not (args.auto and args.app):
        raise RuntimeError('Pad preflight requires --auto --app')
    if args.server and (not args.auto or args.proxy or args.random_port):
        raise RuntimeError('自管入口仅用于自动选路，不能叠加其他代理。')
    if args.udp and not args.server:
        raise RuntimeError('UDP 中继仅限自管入口')
    if not args.server and args.server_port!=443:
        raise RuntimeError('自定义端口需要 --server')
    if args.auto and (args.redmi or args.stream or args.random_port):
        raise RuntimeError("automatic routing requires the TL4 application or a two-node check")
    if (args.baseline or args.original or args.large_first) and not args.stream: raise RuntimeError("source selection requires a TL4 stream trial")
    if args.constrained and not args.stream:raise RuntimeError('rate limit is for the synthetic stream only')
    os.umask(0o077)
    exe=binary()
    command=[sys.executable,'-B',ROOT/'tools/mesh/roundtrip.py']
    if args.pad_check:
        if not args.auto:
            raise RuntimeError('Pad route check needs --auto')
        from pad_sampler import PadSampler
        PadSampler().check()
        command=pad_check_command(args.server)
    if args.redmi or args.stream:
        model=subprocess.check_output(['adb','-d','shell','getprop','ro.product.model'],text=True,timeout=6).strip()
        if model!=(args.redmi or args.stream):raise RuntimeError('USB hardware mismatch')
        base=Path(tempfile.mkdtemp(dir=ROOT/'.build/mesh',prefix='public-'))
        print('Test report',base.name,flush=True)
        command=[sys.executable,'-B',ROOT/'tools/mesh/device.py','--model',model,
                 '--stream' if args.stream else '--network','--child',base/'relay']
        if args.baseline:command.append('--baseline')
        if args.original:command.append('--original')
        if args.large_first:command.append('--large-first')
    if args.app:
        app=Path.home()/'Applications/TouchLab.app/Contents/MacOS/TouchLab'
        if not (app.parents[1]/'Helpers/touchmesh').is_file():raise RuntimeError('need TouchLab v0.1.25')
        if subprocess.run(['pgrep','-x','TouchLab'],stdout=subprocess.DEVNULL).returncode==0:
            raise RuntimeError('请先退出正在运行的触界')
        command=[app]
    with tempfile.TemporaryDirectory(prefix='touchlab-wan-',dir='/private/tmp') as tmp, socket.socket() as front, socket.socket() as direct:
        front.setblocking(False)
        front.bind((LOOP,0))
        direct.setblocking(False)
        direct.bind((LOOP,0))
        home=Path(tmp)
        if args.server:
            ssh,entry,name=await own_relay(args.server,args.server_port,front.getsockname()[1],900 if args.app else 115,args.udp)
            print('TLS passthrough self-hosted',flush=True)
        elif args.random_port:
            ssh,entry=await connect(home,front.getsockname()[1],args.proxy)
            name=None
        else:
            ssh,entry,name=await connect(home,front.getsockname()[1],args.proxy,True)
            print('TLS passthrough 443',flush=True)
        udp_ready=asyncio.Event()
        async def enable_udp(host,pad,fingerprint):
            ssh.stdin.write(relay_keys(host,pad,fingerprint))
            await ssh.stdin.drain()
            await asyncio.wait_for(udp_ready.wait(),4)
            print('TL_PHASE udp-listening',flush=True)
        async def drain():
            if args.udp:
                if await ssh.stdout.readline()!=b'UDP_LISTENER_READY\n':
                    return
                udp_ready.set()
                while line:=await ssh.stdout.readline():
                    if re.fullmatch(rb'UDP_FLOW(?: [0-9]{1,12}){7}\n',line):
                        print('TL_PHASE udp-flow'+line[8:-1].decode('ascii'),flush=True)
                    elif re.fullmatch(rb'UDP_EDGE(?: [0-9]{1,12}){12}\n',line):
                        print('TL_PHASE udp-edge'+line[8:-1].decode('ascii'),flush=True)
                return
            while await ssh.stdout.read(2048):pass
        monitor=asyncio.create_task(drain())
        origin=direct.getsockname()[1]
        target=entry if name=='ip' else (name or entry[0],entry[1])
        proxy=work=None
        try:
            proxy=await asyncio.start_server(lambda r,w:local_origin(r,w,target,origin),LOOP,0,limit=8192)
            proxy_port=proxy.sockets[0].getsockname()[1]
            mode='wan-auto' if args.auto else 'wan-relay'
            work=asyncio.create_task(run(exe,home,command,False,(entry[0],LOOP,mode),front,
                                         advertise=entry,proxy_port=proxy_port,origin=direct,hostname=name,
                                         test_rate=125000 if args.constrained else None,
                                         pad_preflight=args.pad_preflight or args.pad_check,
                                         relay_bps=relay_video_budget(args.server,args.server_port) if args.udp else None,
                                         enable_udp=enable_udp if args.udp else None))
            finished,_=await asyncio.wait([work,monitor],timeout=900 if args.app else 110,
                                           return_when=asyncio.FIRST_COMPLETED)
            if work in finished:return work.result()
            raise RuntimeError('tunnel closed or trial expired')
        finally:
            if proxy is not None:
                proxy.close()
            if work is not None:
                work.cancel()
            await stop(ssh)
            await asyncio.gather(*(t for t in (work,monitor) if t is not None),return_exceptions=True)
            print('Temporary tunnel closed',flush=True)


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    target=cli.add_mutually_exclusive_group()
    target.add_argument('--redmi',metavar='MODEL',help='run a background encrypted data test with the specified USB device')
    target.add_argument('--stream',metavar='MODEL',help='receive synthetic H264, no screen access')
    cli.add_argument('--constrained',action='store_true',help='cap synthetic stream downlink at 1 Mbps')
    video=cli.add_mutually_exclusive_group()
    video.add_argument('--original',action='store_true',help='replay old sample with the new sender')
    video.add_argument('--baseline',action='store_true',help='use retained v0.1.23 reference probe')
    video.add_argument('--large-first',action='store_true',help='start the synthetic sample at its largest keyframe')
    target.add_argument('--app',action='store_true',help='launch installed Mac client for one 15-minute session')
    target.add_argument('--pad-check',action='store_true',help='check the installed Pad helper over USB using random payloads only')
    cli.add_argument('--auto',action='store_true',help='allow Cloudflare STUN and direct UDP, retaining the private relay')
    cli.add_argument('--pad-preflight',action='store_true',help='test TLS via the USB Pad before issuing single-use keys')
    cli.add_argument('--server',help='use the named SSH user@public-IPv4 for an on-demand TLS listener')
    cli.add_argument('--server-port',type=int,default=443)
    cli.add_argument('--udp',action='store_true',help='try a session-bound UDP relay before TLS fallback')
    cli.add_argument('--random-port',action='store_true',help='legacy TL3 raw TCP forward')
    cli.add_argument('--proxy',action='store_true',help='use existing local HTTP proxy on port 7897 for SSH')
    try:
        sys.exit(asyncio.run(main(cli.parse_args())))
    except (KeyboardInterrupt,asyncio.CancelledError):
        sys.exit(130)
    except (RuntimeError,TimeoutError,OSError) as exc:
        sys.exit(str(exc) or type(exc).__name__)
