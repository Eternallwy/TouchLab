"""Offline TL5 lifecycle. Use only ephemeral local identities and loopback sockets."""
import asyncio
import base64
from contextlib import closing
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import tempfile

import headscale
import pairing_cert
from headscale import LOOP
from pairing_mesh import MeshRoom
from pairing_service import API, Rooms, server_tls
from relay_listener import HEADER, TAG

LAB = Path(__file__).resolve().parents[2]/'.build/mesh'


class LocalRoom(MeshRoom):
    # The apps require a public IP for production. The test binary uses the
    # existing JoinLab entry with this in-process private TLS control proxy.
    proxy = None

    async def settings(self):
        options = await asyncio.to_thread(headscale.settings, self.home,
                                          (LOOP, self.port), endpoint=True)
        _, tls, private, _ = options
        self.proxy = await asyncio.start_server(
            lambda r, w: headscale.bridge(r, w, private, tls), LOOP, 0)
        return options

    async def close(self):
        if self.proxy:
            self.proxy.close()
        await super().close()
        if self.proxy:
            await self.proxy.wait_closed()


async def claim(port, tls, room, ticket):
    reader, writer = await asyncio.open_connection(LOOP, port, ssl=tls)
    try:
        data = json.dumps(dict(room=room)).encode('ascii')
        writer.write((f'POST /v1/claim HTTP/1.1\r\nHost: {LOOP}:{port}\r\n'
                      f'Authorization: Bearer {ticket}\r\nContent-Type: application/json\r\n'
                      f'Content-Length: {len(data)}\r\n\r\n').encode('ascii') + data)
        await writer.drain()
        head = await reader.readuntil(b'\r\n\r\n')
        return int(head.split()[1]), json.loads(await reader.read())
    finally:
        writer.close()


async def feedback(child, prefix):
    while True:
        line = await asyncio.wait_for(child.stdout.readline(), 30)
        if not line or line.startswith(b'--- FAIL'):
            raise RuntimeError('test subprocess failed at ' + prefix.decode('ascii'))
        if line.startswith(b'FIXTURE '):
            raise RuntimeError(line.decode('utf-8'))
        if line.startswith(prefix):
            return line.rstrip()


async def send(child, line):
    child.stdin.write(line + b'\n')
    await child.stdin.drain()


async def child(exe, *args):
    return await asyncio.create_subprocess_exec(
        LAB/exe, *args, env={'PATH':'/usr/bin:/bin', 'TOUCHLAB_SESSION':'1',
                            'TMPDIR':'/private/tmp', 'HOME':os.environ['TMPDIR']},
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)


async def probe_udp(port, host, pad, pin):
    keys = [hmac.digest(key.encode(), b'touchlab/udp/v1/' + pin.encode(), 'sha256')
            for key in (host, pad)]
    loop = asyncio.get_running_loop()
    with closing(socket.socket(socket.AF_INET, socket.SOCK_DGRAM)) as a, \
            closing(socket.socket(socket.AF_INET, socket.SOCK_DGRAM)) as b:
        for i, sock in enumerate((a,b)):
            sock.setblocking(False)
            packet = HEADER.pack(b'TLU1', 1+i, 3, 1) + secrets.token_bytes(16)
            packet += hmac.digest(keys[i], packet, 'sha256')[:TAG]
            await loop.sock_sendto(sock, packet, (LOOP, port))
        reply, _ = await asyncio.wait_for(loop.sock_recvfrom(a, 1500), 2)
        assert reply[:-TAG] == packet[:-TAG]
        assert hmac.compare_digest(hmac.digest(keys[0], reply[:-TAG], 'sha256')[:TAG], reply[-TAG:])


async def exercise(home, api_port, api_tls, token, rooms, children):
    mac = await child('pairinghost-test')
    children.append(mac)
    await send(mac, json.dumps(dict(ip=LOOP,port=api_port,pin=headscale.cert_pin(home),
                                    token=token)).encode('ascii'))
    info = json.loads(await feedback(mac, b'{'))
    tl5, ip, port, pin, room, ticket, tail = info['invitation'].split('|')
    assert (tl5, ip, int(port), pin, tail) == ('TL5', LOOP, api_port, headscale.cert_pin(home), '')
    role, mode, mesh_port, address, room_pin, key, label = info['command'].split()
    assert (role, mode, address, label) == ('host', 'wan-auto', LOOP, 'udp')
    backend = rooms.backend
    local_port = backend.proxy.sockets[0].getsockname()[1]
    host = await child('sessionlab.test', '-test.run=^TestPairingHelper$')
    children.append(host)
    await send(host, f'host {local_port} {key}'.encode('ascii'))
    with closing(socket.socket(socket.AF_INET, socket.SOCK_DGRAM)) as control:
        control.bind((LOOP, 0))
        await send(host, f'CONTROL {control.getsockname()[1]}'.encode('ascii'))
        await feedback(host, b'UP')
        print('PASS  pinned TLS create and early host enrollment, wrong pin rejected',flush=True)
        a, b = await asyncio.gather(*(claim(api_port, api_tls, room, ticket) for _ in range(2)))
        assert sorted([a[0], b[0]]) == [200,410]
        data = (a if a[0] == 200 else b)[1]
        assert set(data)=={'room', 'pin', 'key', 'port', 'ttl'} and data['room']==room
        assert data['port']==int(mesh_port) and data['pin']==room_pin and data['key']!=key
        await probe_udp(data['port'], key, data['key'], room_pin)
        print('PASS  atomic claim, one-use keys and authenticated UDP probe',flush=True)
        tablet = await child('sessionlab.test', '-test.run=^TestPairingHelper$')
        children.append(tablet)
        await send(tablet, f"pad {local_port} {data['key']}".encode('ascii'))
        await asyncio.gather(feedback(host,b'READY '),feedback(tablet,b'READY '))
        await send(mac,b'ACTIVATE')
        await feedback(mac,b'ACTIVE')
        for size in (28,8192,68,88):
            for source,target in ((host,tablet),(tablet,host)):
                msg = b'SESSION ' + base64.b64encode(secrets.token_bytes(size))
                await send(source,msg)
                assert await feedback(target,b'SESSION ') == msg
        print('PASS  Swift approval, host lease, two helper pipes and ordered DERP transfer',flush=True)
        await send(mac,b'END')
        await feedback(mac,b'ENDED')
        assert await mac.wait()==0
        assert rooms.backend is None and rooms.phase=='idle' and not backend.home.exists()
        assert backend.udp is None and backend.front is None and not backend.peers
        assert backend.server.returncode is not None and backend.relay is None
        assert (await claim(api_port, api_tls, room, ticket))[0]==410
        print('PASS  explicit end, stale claim refused, nodes, sockets and cache retired',flush=True)


async def check(home):
    os.environ['TMPDIR'] = str(home)
    home = home/'tls'
    pairing_cert.create(home, LOOP)
    tls = ssl.create_default_context(cafile=str(home/'server.crt'))
    token = secrets.token_urlsafe(32)
    with closing(socket.socket()) as sock:
        sock.bind((LOOP, 0))
        mesh_port = sock.getsockname()[1]
    exe = headscale.binary()
    rooms = Rooms(token, lambda: LocalRoom(exe, home, LOOP, mesh_port, LOOP))
    api = API(rooms)
    children = []
    try:
        async with await asyncio.start_server(
                api.serve, LOOP, 0, ssl=server_tls(home/'server.crt',home/'server.key'), limit=8192) as listener:
            api_port = listener.sockets[0].getsockname()[1]
            await exercise(home, api_port, tls, token, rooms, children)
    finally:
        for proc in children:
            if proc.returncode is None:
                proc.stdin.close()
                try:
                    await asyncio.wait_for(proc.wait(), 2)
                except asyncio.TimeoutError:
                    proc.kill()
                    await proc.wait()
        await api.close()


if __name__ == '__main__':
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='tl5-') as tmp:
        asyncio.run(asyncio.wait_for(check(Path(tmp)), 100))
