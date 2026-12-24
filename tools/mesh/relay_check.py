"""Explicit check of the configured service using disposable synthetic data only."""
import asyncio
import os
import secrets
import socket
import statistics
import struct
import time

from relay_listener import HEADER, TAG
from tunnel import ROOT, hmac, own_relay, stop


async def verify(ssh, endpoint, host, pad):
    loop = asyncio.get_running_loop()
    keys = [None, secrets.token_bytes(32), secrets.token_bytes(32)]
    for sock in (host, pad):
        sock.connect(endpoint)
        sock.setblocking(False)

    def packet(role, kind, seq, payload, key):
        body = HEADER.pack(b'TLU1', role, kind, seq) + payload
        return body + hmac.digest(keys[key], body, 'sha256')[:TAG]

    async def receive(sock, expected):
        data = await asyncio.wait_for(loop.sock_recv(sock, 1500), 2)
        if data != expected:
            raise RuntimeError('中继返回的数据或会话标记不匹配')

    async def send(role, kind, seq, data):
        src, dst = (host, pad) if role == 1 else (pad, host)
        src.send(packet(role, kind, seq, data, role))
        await receive(dst, packet(role, kind, seq, data, 3-role))

    ssh.stdin.write((' '.join(key.hex() for key in keys[1:])+'\n').encode())
    await ssh.stdin.drain()
    if await asyncio.wait_for(ssh.stdout.readline(), 3) != b'UDP_LISTENER_READY\n':
        raise RuntimeError('控制管道未就绪')
    a, b = secrets.token_bytes(16), secrets.token_bytes(16)
    host.send(packet(1, 3, 1, a, 1))
    await asyncio.sleep(.10)
    await send(2, 3, 1, b)
    await send(1, 4, 2, b)
    await send(1, 3, 3, a)
    await send(2, 4, 2, a)
    elapsed = []
    for n in range(8):
        data = secrets.token_bytes(1188)
        await send(1, 2, n+4, data)
        # Discard the first delivery and ask for the same encrypted envelope.
        t = time.perf_counter()
        pad.send(packet(2, 5, n+3, struct.pack('!QQ', n+4, 1), 2))
        await receive(pad, packet(1, 2, n+4, data, 2))
        elapsed.append(1000*(time.perf_counter()-t))
        await asyncio.sleep(.025)
    print('北京服务模拟补片 8/8，Mac 发起请求至收到副本中位 %.2f ms，最长 %.2f ms' %
          (statistics.median(elapsed), max(elapsed)))


async def main():
    os.environ['TOUCHLAB_RELAY_SERVICE'] = '1'
    target = (ROOT / '.build/mesh/relay-target').read_text().strip()
    with socket.socket() as local, socket.socket(type=socket.SOCK_DGRAM) as host, \
            socket.socket(type=socket.SOCK_DGRAM) as pad:
        local.bind(('127.0.0.1', 0))
        ssh, endpoint, _ = await own_relay(target, 443, local.getsockname()[1], 115, True)
        try:
            await verify(ssh, endpoint, host, pad)
        finally:
            ssh.stdin.close()
            await stop(ssh)


if __name__ == '__main__':
    asyncio.run(main())
