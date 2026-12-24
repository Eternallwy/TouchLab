#!/usr/bin/env python3
"""Temporary loopback Headscale and embedded DERP for a pair of tsnet clients.

python3 -B tools/mesh/headscale.py --prepare
python3 -B tools/mesh/headscale.py --check
python3 -B tools/mesh/headscale.py [--outage] -- <command> [args...]
python3 -B tools/mesh/headscale.py --device MAC_IPV4 PHONE_IPV4 direct|relay -- <command> [args...]
python3 -B tools/mesh/headscale.py --endpoint MAC_IPV4 PHONE_IPV4 direct|relay|auto -- <command> [args...]

Device mode exposes only the DERP protocol on the Mac's private IPv4.
The command owns USB forwarding for the loopback control endpoint.
Endpoint mode shares a pinned TLS port between control and DERP, without USB.
"""
import asyncio
from contextlib import asynccontextmanager, closing, nullcontext
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import pwd
import re
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import zlib

VERSION = '0.29.9'
NAME = f'headscale_{VERSION}_darwin_arm64'
BASE = f'https://github.com/juanfont/headscale/releases/download/v{VERSION}/'
# SHA-256 in the official v0.29.9 release metadata and checksums.txt.
SHA256 = 'cccc19dbfc704f150ba8be5ee5195091ea2f45a98588e3e7923c698d5bce10e9'
CACHE = Path(__file__).resolve().parents[2]/'.build/mesh/headscale'
LOOP = '127.0.0.1'
PRIVATE = tuple(map(ipaddress.IPv4Network, ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16')))


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def binary(prepare=False):
    require((platform.system(),platform.machine())==('Darwin','arm64'), '仅支持 Apple Silicon Mac')
    CACHE.mkdir(mode=0o700,parents=True,exist_ok=True)
    exe = CACHE/NAME
    if not exe.exists():
        require(prepare, "请先运行 python3 -B tools/mesh/headscale.py --prepare 下载并校验 Headscale")
        with tempfile.TemporaryDirectory(dir=CACHE) as scratch:
            tmp = Path(scratch)
            for asset in ('checksums.txt', NAME):
                subprocess.run(['/usr/bin/curl','-q','-fsSL','--proto','=https','--proto-redir','=https',
                                '--max-time','360','--retry','2','-o',tmp/asset,BASE+asset],check=True)
                if asset=='checksums.txt':
                    require([SHA256, NAME] in [line.split() for line in (tmp/asset).read_text().splitlines()],
                            '官方校验清单与固定版本不符')
            require(hashlib.sha256((tmp/NAME).read_bytes()).hexdigest()==SHA256, '下载校验失败')
            (tmp/NAME).chmod(0o700)
            (tmp/NAME).replace(exe)
    require(not exe.is_symlink() and hashlib.sha256(exe.read_bytes()).hexdigest()==SHA256,
            '本地 Headscale 文件与官方校验值不符')
    return exe


def device_args(mac,phone,mode,*,endpoint=False):
    for address in (mac,phone):
        try:
            ip = ipaddress.IPv4Address(address)
        except ipaddress.AddressValueError:
            raise RuntimeError('Mac 和手机均须使用 RFC1918 私有 IPv4 地址') from None
        require(str(ip)==address and any(ip in subnet for subnet in PRIVATE),
                'Mac 和手机均须使用 RFC1918 私有 IPv4 地址')
    require(mac!=phone,'两台设备地址必须不同')
    require(mode in ('direct','relay') or endpoint and mode=='auto','无效的组网模式')
    return mac,phone,('wan-'+mode if endpoint else mode)


def cert_pin(home):
    der = ssl.PEM_cert_to_DER_cert((home/'server.crt').read_text())
    return hashlib.sha256(der).hexdigest()


# Only the explicit TL4 automatic trial may advertise this STUN-only node.
# Resolve via the Mac's system DNS. The Android helper is a standalone Go
# binary and cannot rely on a libc resolver. Never accept a supplied host.
STUN_NAME = 'stun.cloudflare.com'
STUN_NETS = tuple(map(ipaddress.IPv4Network, ('162.158.0.0/15', '141.101.64.0/18')))


def allowed_stun(value):
    try:
        ip = ipaddress.IPv4Address(value)
    except (ipaddress.AddressValueError, TypeError):
        return False
    return str(ip)==value and any(ip in net for net in STUN_NETS)


async def discover_stun(*, backup=False):
    try:
        records = await asyncio.wait_for(asyncio.get_running_loop().getaddrinfo(
            STUN_NAME, 3478, family=socket.AF_INET, type=socket.SOCK_DGRAM), 3)
    except (OSError, asyncio.TimeoutError):
        return ()
    # Take at most two distinct answers from the same lookup. Both clients
    # receive the pinned values, with no resolver or new hosts on the tablet.
    addresses = dict.fromkeys(addr[0] for *_,addr in records if allowed_stun(addr[0]))
    return tuple(addresses)[:2 if backup else 1]


def settings(home,relay=None,*,endpoint=False,hostname=None,stun_ipv4=()):
    # Do not let ambient HEADSCALE_* variables select an external DB or CLI.
    env = dict(PATH='/usr/bin:/bin',HOME=str(home),TMPDIR=str(home))
    with closing(socket.socket()) as tcp, closing(socket.socket(type=socket.SOCK_DGRAM)) as udp:
        tcp.bind((LOOP,0))
        udp.bind((LOOP,0))
        port, stun = tcp.getsockname()[1], udp.getsockname()[1]
    addr,relay_port = relay or (LOOP,port)
    san = f'IP:{LOOP}' + (f',IP:{addr}' if addr!=LOOP else '')
    if hostname=='ip':
        require(endpoint and ipaddress.IPv4Address(addr).is_global and not ipaddress.IPv4Address(addr).is_multicast and
                (relay_port==443 or 1024<=relay_port<=65535), 'invalid self-hosted endpoint')
    elif hostname:
        require(relay_port==443 and len(hostname)<=126 and re.fullmatch(
            r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?:pinggy-free\.link|pinggy\.link|pinggy\.io)',hostname),
            'invalid TLS route')
        san+=',DNS:'+hostname
    (home/'openssl.cnf').write_text('[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n'
            f'[dn]\nCN=127.0.0.1\n[ext]\nsubjectAltName={san}\n')
    subprocess.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1',
                    '-config','openssl.cnf','-keyout','server.key','-out','server.crt'],
                   cwd=home,env=env,check=True,capture_output=True,timeout=15)
    cert = home/'server.crt'
    fingerprint = cert_pin(home)
    tls = ssl.create_default_context(cafile=str(cert))
    # Headscale reads its local map with yaml.v3 (lower-case field names).
    # In device mode advertise only the filtered TLS listener. Headscale
    # requires its own STUN socket, but it stays unadvertised on loopback.
    name = 'TouchLab Local' if relay else 'TouchLab Loopback'
    region = dict(regionid=999,regioncode='touchlab',regionname=name,
                  nodes=[dict(name='999a',regionid=999,hostname=addr if hostname=='ip' else hostname or addr,ipv4=addr,ipv6='none',
                              derpport=relay_port,stunport=-1 if relay else stun,
                              certname='sha256-raw:'+fingerprint)])
    # A standalone STUN-only region could be selected as tsnet's home DERP.
    # Keep a single region with its pinned TLS node first. Netcheck rotates
    # through the STUN addresses on retries until the first reply arrives.
    require(len(stun_ipv4)<=2 and len(set(stun_ipv4))==len(stun_ipv4) and
            (len(stun_ipv4)<2 or hostname=='ip'), 'invalid STUN-only addresses')
    for name_id,ip in zip(('999stun','999stun2'),stun_ipv4):
        require(endpoint and hostname and allowed_stun(ip),'invalid STUN-only address')
        region['nodes'].append(dict(name=name_id,regionid=999,hostname=STUN_NAME,
            ipv4=ip,ipv6='none',stunport=3478,stunonly=True))
    (home/'derp.yaml').write_text("regions:\n  999: "+json.dumps(region)+"\n")
    config = dict(
        server_url=f'https://{addr}:{relay_port}' if endpoint else f'https://{LOOP}:{port}',
        listen_addr=f'{LOOP}:{port}',
        metrics_listen_addr=LOOP+':0',grpc_listen_addr=LOOP+':0',grpc_allow_insecure=False,
        unix_socket=str(home/'hs.sock'),unix_socket_permission='0600',
        tls_cert_path=str(cert),tls_key_path=str(home/'server.key'),
        noise=dict(private_key_path=str(home/'noise.key')),
        prefixes=dict(v4='100.64.0.0/10',v6='fd7a:115c:a1e0::/48',allocation='sequential'),
        dns=dict(magic_dns=False,override_local_dns=False,nameservers={"global":[]}),
        database=dict(type='sqlite',sqlite=dict(path=str(home/'db.sqlite'))),
        derp=dict(server=dict(enabled=True,region_id=999,region_code='touchlab',
            region_name=name,verify_clients=True,private_key_path=str(home/'derp.key'),
            stun_listen_addr=f'{LOOP}:{stun}',automatically_add_embedded_derp_region=False),
            urls=[],paths=[str(home/'derp.yaml')],auto_update_enabled=False),
        disable_check_updates=True,auto_update=dict(enabled=False),logtail=dict(enabled=False),
        taildrop=dict(enabled=False),log=dict(level='warn'))
    (home/'config.yaml').write_text(json.dumps(config))
    return env,tls,port,stun


async def pump(reader,writer,*,totals=None,direction=None):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
        if totals is not None:
            totals[direction]+=len(data)


def upstream_request(header,port,endpoint):
    # Construct one allowed HTTP/1.1 request. Never forward arbitrary headers,
    # paths or a client-supplied body to the Headscale HTTP router.
    line,*fields = header[:-4].split(b'\r\n')
    values = {}
    for field in fields:
        key,sep,value = field.partition(b':')
        key = key.lower()
        if not sep or not key or key in values or key.strip()!=key:
            return None
        values[key] = value.strip()
    if b'transfer-encoding' in values or values.get(b'content-length',b'0')!=b'0':
        return None
    host = f'Host: {LOOP}:{port}\r\n'.encode()
    upgrade = values.get(b'upgrade',b'').lower()
    if endpoint and not upgrade and re.fullmatch(rb'GET /key(?:\?v=[0-9]{1,8})? HTTP/1\.1',line):
        return (line+b'\r\n'+host+b'Connection: close\r\n\r\n', None)
    if values.get(b'connection',b'').lower()!=b'upgrade':
        return None
    if line==b'GET /derp HTTP/1.1' and upgrade==b'derp':
        return (line+b'\r\n'+host+b'Connection: Upgrade\r\nUpgrade: DERP\r\n\r\n', upgrade)
    if endpoint and line in (b'GET /ts2021 HTTP/1.1', b'POST /ts2021 HTTP/1.1') and upgrade==b'tailscale-control-protocol':
        handshake = values.get(b'x-tailscale-handshake',b'')
        if re.fullmatch(rb'[A-Za-z0-9+/]{1,4096}={0,2}',handshake):
            return (b'POST /ts2021 HTTP/1.1\r\n'+host+
                    b'Connection: Upgrade\r\nUpgrade: tailscale-control-protocol\r\nContent-Length: 0\r\n'
                    b'X-Tailscale-Handshake: '+handshake+b'\r\n\r\n',upgrade)
    return None


async def filtered_request(client,reply,port,endpoint):
    # The pinned tsnet client uses plain DERP upgrade over TLS. The two
    # HTTP latency checks need no access to the Headscale router.
    header = await asyncio.wait_for(client.readuntil(b'\r\n\r\n'),4)
    line = header.partition(b'\r\n')[0]
    if line in (b'HEAD /derp/probe HTTP/1.1',b'GET /derp/probe HTTP/1.1',
                b'GET /derp/latency-check HTTP/1.1'):
        reply.write(b'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
        await reply.drain()
        return None
    request = upstream_request(header,port,endpoint)
    if request is not None:
        return request
    reply.write(b'HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
    await reply.drain()
    return None


async def paced_pump(reader,writer,byte_rate):
    # Synthetic test only. Preserve ordering and charge every forwarded byte.
    loop=asyncio.get_running_loop()
    deadline=loop.time()
    while data:=await reader.read(2000):
        deadline=max(deadline,loop.time()-0.003)+len(data)/byte_rate
        await asyncio.sleep(max(0,deadline-loop.time()))
        writer.write(data)
        await writer.drain()


async def bridge(client,reply,port,tls,*,filtered=False,endpoint=False,trace=False,test_rate=None):
    writers, tasks = [reply], []
    try:
        if filtered:
            request = await filtered_request(client,reply,port,endpoint)
            if request is None:
                return
        backend,send = await asyncio.wait_for(asyncio.open_connection(LOOP,port,ssl=tls),5)
        writers.append(send)
        if filtered:
            message,upgrade = request
            if trace:
                stage={None:'key',b'derp':'derp',b'tailscale-control-protocol':'control'}[upgrade]
                print('WAN_REQUEST',stage,flush=True)
            send.write(message)
            await send.drain()
            if upgrade is None:
                # /key has no request body. Only copy the single response.
                await asyncio.wait_for(pump(backend,reply),5)
                return
            # Only stream application bytes after Headscale has switched to
            # the intended protocol. Pending bytes cannot become HTTP calls.
            response = await asyncio.wait_for(backend.readuntil(b'\r\n\r\n'),5)
            if not response.startswith(b'HTTP/1.1 101 ') or b'\r\nupgrade: '+upgrade+b'\r\n' not in response.lower():
                return
            if trace:print('WAN_UPGRADE',stage,flush=True)
            reply.write(response)
            await reply.drain()
        limited=test_rate and filtered and upgrade==b'derp'
        if limited: print('DERP_TEST_KBPS',test_rate*8//1000,flush=True)
        totals=[0,0] if trace and filtered and not limited else None
        down=paced_pump(backend,reply,test_rate) if limited else pump(backend,reply,totals=totals,direction=1)
        tasks = [asyncio.create_task(pump(client,send,totals=totals,direction=0)),asyncio.create_task(down)]
        started=asyncio.get_running_loop().time()
        done,_=await asyncio.wait(tasks,return_when=asyncio.FIRST_COMPLETED)
        if totals is not None:
            # Observe termination at the two sockets, never print payloads or addresses.
            source='both' if len(done)==2 else 'remote' if tasks[0] in done else 'local'
            elapsed=round((asyncio.get_running_loop().time()-started)*1000)
            print('WAN_STREAM_END',stage,source,'ms',elapsed,'in',totals[0],'out',totals[1],flush=True)
    except (OSError,asyncio.TimeoutError,asyncio.IncompleteReadError,asyncio.LimitOverrunError):
        pass
    finally:
        for writer in writers:
            writer.close()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks,return_exceptions=True)


@asynccontextmanager
async def derp_listener(front,phone,home,port,tls,*,endpoint=False,trace=False,test_rate=None):
    if front is None:
        yield
        return
    allowed = {front.getsockname()[0],phone}
    server_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server_tls.load_cert_chain(home/'server.crt',home/'server.key')
    loop = asyncio.get_running_loop()
    clients = set()

    async def serve(conn):
        if trace:print('WAN_OPEN',flush=True)
        reader = asyncio.StreamReader(limit=8192)
        protocol = asyncio.StreamReaderProtocol(reader)
        try:
            transport,_ = await loop.connect_accepted_socket(lambda:protocol,conn,
                            ssl=server_tls,ssl_handshake_timeout=5,ssl_shutdown_timeout=1)
        except (OSError,asyncio.TimeoutError):
            conn.close()
            return
        if trace:print('WAN_TLS',flush=True)
        writer = asyncio.StreamWriter(transport,protocol,reader,loop)
        await bridge(reader,writer,port,tls,filtered=True,endpoint=endpoint,trace=trace,test_rate=test_rate)

    async def accept():
        while True:
            conn,peer = await loop.sock_accept(front)
            # Refuse all other sources before even starting a TLS handshake.
            if peer[0] not in allowed or len(clients)>=32:
                conn.close()
                continue
            task = asyncio.create_task(serve(conn))
            clients.add(task)
            task.add_done_callback(clients.discard)

    front.listen(16)
    listener = asyncio.create_task(accept())
    try:
        yield
    finally:
        listener.cancel()
        await asyncio.gather(listener,return_exceptions=True)
        front.close()
        for task in clients:
            task.cancel()
        await asyncio.gather(*clients,return_exceptions=True)
        if not listener.cancelled():
            listener.result()


async def probe(port,path,tls=None,host=LOOP,hostname=None):
    reader,writer = await asyncio.open_connection(host,port,ssl=tls,server_hostname=hostname)
    try:
        writer.write(f'GET {path} HTTP/1.1\r\nHost: {LOOP}:{port}\r\nConnection: close\r\n\r\n'.encode())
        await writer.drain()
        return b' 200 ' in await reader.readline()
    finally:
        writer.close()


def stun_ready(port):
    # Headscale accepts the tsnet STUN Binding request with SOFTWARE and a
    # FINGERPRINT. Only ever probe the UDP port chosen for this local run.
    tx = os.urandom(12)
    request = bytes.fromhex('0001 0014 2112a442')+tx+bytes.fromhex('8022 0008')+b'tailnode'
    fingerprint = zlib.crc32(request)^0x5354554e
    with socket.socket(type=socket.SOCK_DGRAM) as sock:
        sock.settimeout(1)
        sock.connect((LOOP,port))
        sock.send(request+bytes.fromhex('8028 0004')+fingerprint.to_bytes(4,'big'))
        reply = sock.recv(1024)
    return reply[:2]==b'\x01\x01' and reply[4:20]==request[4:20]


async def stop(proc):
    if proc is None:
        return
    try:
        os.killpg(proc.pid,signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        await asyncio.wait_for(proc.wait(),4)
    except asyncio.TimeoutError:
        pass
    try:
        os.killpg(proc.pid,signal.SIGKILL)
    except ProcessLookupError:
        pass
    await proc.wait()


def enrollment_ttls(supervised):
    # The Mac has five minutes to start, plus launch and registration.
    # Only the tablet needs another two minutes for the invitation.
    return (360, 480) if supervised else (300, 300)


def command_env(home,control,host,pad,device,hostname=None):
    env = dict(PATH=os.environ['PATH'],LANG='en_US.UTF-8',TMPDIR=os.environ.get('TMPDIR','/private/tmp'),
               TOUCHLAB_CONTROL_URL=f'http://{LOOP}:{control}')
    if device is None:
        env.update(HOME=str(home),TOUCHLAB_HOST_KEY=host,TOUCHLAB_PAD_KEY=pad,
                   SSL_CERT_FILE=str(home/'server.crt'))
    else:
        mac,phone,mode = device
        if mode.startswith('wan-'):
            env['TOUCHLAB_CONTROL_URL'] = f'https://{mac}:{control}'
            fields = (mode,str(control),mac,cert_pin(home),host,pad) + ((hostname,) if hostname else ())
        else:
            fields = (mode,str(control),mac,phone,host,pad)
        require(all(re.fullmatch(r'[A-Za-z0-9_-]{16,192}',s) for s in (host,pad)),
                '临时凭据格式无效')
        path = home/'mesh-session'
        with os.fdopen(os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600),'w') as stream:
            stream.write(' '.join(fields)+'\n')
        env.update(HOME=pwd.getpwuid(os.getuid()).pw_dir,TOUCHLAB_MESH_FILE=str(path))
    return env


async def run(exe,home,command,outage,device=None,front=None,*,advertise=None,proxy_port=None,origin=None,hostname=None,test_rate=None,pad_preflight=False,enable_udp=None,relay_bps=None):
    require((device is None)==(front is None) and not (device and outage),'无效的测试模式')
    endpoint = bool(device and device[2].startswith('wan-'))
    if advertise:
        require(endpoint and front.getsockname()[0]==LOOP and device[1]==LOOP and origin is not None and origin.getsockname()[0]==LOOP and
                advertise[0]==device[0] and ipaddress.IPv4Address(advertise[0]).is_global and
                0<advertise[1]<=65535,'临时隧道地址无效')
    entry=advertise or (front.getsockname() if front else None)
    if enable_udp:
        require(advertise and hostname=='ip' and device[2]=='wan-auto','UDP requires an automatic self-hosted trial')
    if pad_preflight:
        require(advertise and hostname and device[2]=='wan-auto' and (hostname=='ip' or advertise[1]==443),
                'Pad preflight requires automatic routing over TLS 443')
    stun_ipv4 = ()
    if advertise and hostname and device[2] == 'wan-auto':
        # Older helpers reject a third map node. Opt in only for paired
        # trials with the updated clients and the self-hosted UDP relay.
        backup = bool(enable_udp) and os.environ.get('TOUCHLAB_P2P_STATS')=='1'
        stun_ipv4 = await discover_stun(backup=backup)
        print('TL_PHASE stun-configured' if stun_ipv4 else 'TL_PHASE stun-unavailable',flush=True)
    env,tls,port,stun = settings(home,entry,endpoint=endpoint,hostname=hostname,stun_ipv4=stun_ipv4)
    args = [exe,'-c',home/'config.yaml']
    def cli(*options):
        result = subprocess.run([*args,'--output','json',*options],env=env,cwd=home,
                                capture_output=True,timeout=8)
        require(result.returncode==0,'Headscale CLI 失败 '+options[0])
        return json.loads(result.stdout)
    server = None
    child = None
    try:
        server = await asyncio.create_subprocess_exec(*args,'serve',cwd=home,env=env,
                    stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
        local = nullcontext() if endpoint else await asyncio.start_server(lambda r,w: bridge(r,w,port,tls),LOOP,0)
        async with (local as proxy,
                    derp_listener(front,device[1] if device else None,home,port,tls,endpoint=endpoint,trace=advertise is not None,test_rate=test_rate),
                    derp_listener(origin,LOOP,home,port,tls,endpoint=True)):
            control = entry[1] if endpoint else proxy.sockets[0].getsockname()[1]
            health_port,health_tls = (port,tls) if endpoint else (control,None)
            for _ in range(100):
                require(server.returncode is None,'Headscale 启动失败')
                try:
                    if (home/'hs.sock').exists() and await asyncio.wait_for(probe(health_port,'/health',health_tls),1):
                        break
                except (OSError,asyncio.TimeoutError):
                    pass
                await asyncio.sleep(.1)
            else:
                raise RuntimeError('本机控制面未就绪')
            require(await asyncio.wait_for(probe(port,'/derp/probe',tls),3),'本机 DERP 未就绪')
            require(stun_ready(stun),'本机 STUN 未就绪')
            if advertise:
                # Preflight the outer route before generating either single-use key.
                started=asyncio.get_running_loop().time()
                server_name=advertise[0] if hostname=='ip' else hostname
                require(await asyncio.wait_for(probe(advertise[1],'/key?v=130',tls,advertise[0],server_name),6),
                        'temporary public registration service did not answer')
                print('WAN_PREFLIGHT_OK',round((asyncio.get_running_loop().time()-started)*1000),'ms',flush=True)
                if pad_preflight:
                    from pad_preflight import check
                    for attempt in range(2):
                        if await check(advertise[0], hostname, tls,advertise[1]):
                            print('TL_PHASE pad-tls-ok',flush=True)
                            break
                        if not attempt:
                            print('TL_PHASE pad-tls-retry',flush=True)
                            await asyncio.sleep(.35)
                    else:
                        print('TL_PHASE pad-tls-failed',flush=True)
                        raise RuntimeError('Pad 无法通过本轮 TLS 预检，未生成配对凭据。')
            user = cli('users','create','touchlab')
            require(str(user['id']).isdigit(),'无法读取试验用户编号')
            is_app = bool(advertise and command and Path(command[0]).name == 'TouchLab')
            def auth(seconds):
                item = cli('preauthkeys','create','--user',str(user['id']),'--expiration',f'{seconds}s','--ephemeral')
                require(not item.get('reusable') and item.get('ephemeral') and item.get('key'),
                        '未能确认临时单次注册密钥')
                return item['key']
            host_ttl, pad_ttl = enrollment_ttls(is_app)
            host = auth(host_ttl)
            issued = asyncio.get_running_loop().time()
            pad = auth(pad_ttl)
            require(host!=pad,'试验密钥重复')
            if is_app:
                print('TL_PHASE enrollment-issued',flush=True)
            relay = (f'TLS DERP {device[0]}:{front.getsockname()[1]} · STUN 不对外发布'
                     if device else f'TLS DERP {port} · STUN {stun}')
            label = f'控制与中继共用 TLS {device[0]}:{control}' if endpoint else f'本机控制面 {control} · {relay}'
            if advertise: label='临时 TLS 入口 · 仅触界协议'
            print(f'Headscale v{VERSION} · {label} · 两枚单次密钥已就绪',flush=True)
            if not command:
                return 0
            # Do not inherit any TS_* overrides, proxy, JVM options or credentials
            # from an unrelated account. The preview receives disposable keys only.
            if enable_udp:
                await enable_udp(host,pad,cert_pin(home))
            child_env = command_env(home,control,host,pad,device,'udp' if enable_udp else hostname)
            if advertise and proxy_port:
                child_env.update(TOUCHLAB_ORIGIN_PORT=str(origin.getsockname()[1]),TOUCHLAB_PROXY_PORT=str(proxy_port))
            if is_app:
                if enable_udp and relay_bps is not None:
                    child_env['TOUCHLAB_RELAY_VIDEO_BPS'] = str(relay_bps)
                    print('TL_PHASE relay-bps',relay_bps,flush=True)
                from mac_app import launch
                # Reserve the full QR lifetime and the tablet's join timeout.
                return await launch(command[0],child_env,register_by=issued+pad_ttl-120-18)
            child = await asyncio.create_subprocess_exec(*command,env=child_env,start_new_session=True,
                                stdin=asyncio.subprocess.PIPE if outage else None,
                                stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.STDOUT)
            async for line in child.stdout:
                if outage and line==b'TOUCHLAB_STOP_LAB\n':
                    require(server is not None and server.returncode is None,'本机服务已提前退出')
                    proxy.close()
                    await stop(server)
                    server=None
                    await asyncio.wait_for(proxy.wait_closed(),2)
                    child.stdin.write(b'STOPPED\n')
                    await child.stdin.drain()
                    continue
                sys.stdout.buffer.write(line.replace(host.encode(),b'[redacted]').replace(pad.encode(),b'[redacted]'))
                sys.stdout.buffer.flush()
            rc=await child.wait()
            require(not outage or rc or server is None,'未执行服务中断测试')
            return rc
    finally:
        await stop(child)
        await stop(server)


async def main(command,outage,device=None):
    loop = asyncio.get_running_loop()
    current = asyncio.current_task()
    for signum in (signal.SIGINT,signal.SIGTERM,signal.SIGHUP):
        loop.add_signal_handler(signum,current.cancel)
    exe = binary()
    with tempfile.TemporaryDirectory(prefix='touchlab-hs-',dir='/private/tmp') as run_dir:
        if not device:
            return await run(exe,Path(run_dir),command,outage)
        with closing(socket.socket(socket.AF_INET,socket.SOCK_STREAM)) as front:
            front.setblocking(False)
            front.bind((device[0],0))
            return await run(exe,Path(run_dir),command,outage,device,front)


if __name__=='__main__':
    if sys.argv[1:]==['--prepare']:
        os.umask(0o077)
        print(binary(prepare=True))
        sys.exit(0)
    os.umask(0o077)
    try:
        args=sys.argv[1:]
        outage=args[:1]==['--outage']
        device=None
        if args and args[0] in ('--device','--endpoint'):
            if len(args)<6: sys.exit(__doc__)
            device=device_args(*args[1:4],endpoint=args[0]=='--endpoint')
            args=args[4:]
        elif outage:
            args=args[1:]
        if args!=['--check'] or outage or device:
            if len(args)<2 or args[0]!='--': sys.exit(__doc__)
        sys.exit(asyncio.run(main(args[1:],outage,device)))
    except asyncio.CancelledError:
        sys.exit(130)
    except (RuntimeError,OSError,ValueError,KeyError,subprocess.SubprocessError) as error:
        sys.exit(str(error) if isinstance(error,RuntimeError) else '联调失败 '+type(error).__name__)
