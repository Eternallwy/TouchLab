"""One isolated Headscale, DERP and opaque datagram relay per active room."""
import asyncio
import hmac
import json
from pathlib import Path
import re
import socket
import ssl
import tempfile

if __package__:
    from . import headscale, relay_listener
else:
    import headscale
    import relay_listener


class MeshRoom:
    def __init__(self, executable, runtime, address, port, bind):
        self.executable = executable
        self.address, self.port, self.bind = address, port, bind
        self.temp = tempfile.TemporaryDirectory(dir=runtime, prefix='room-')
        self.home = Path(self.temp.name)
        self.server = self.front = self.udp = self.expiry = self.relay = None
        self.peers = set()

    async def settings(self):
        stun = await headscale.discover_stun(backup=True)
        return await asyncio.to_thread(headscale.settings, self.home, (self.address, self.port),
                                       endpoint=True, hostname='ip', stun_ipv4=stun)

    async def start(self):
        env, tls, private, stun = await self.settings()
        args = [self.executable, '-c', self.home/'config.yaml']
        self.server = await asyncio.create_subprocess_exec(
            *args, 'serve', cwd=self.home, env=env, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True)
        for _ in range(60):
            if self.server.returncode is not None:
                raise RuntimeError('control startup failed')
            try:
                if (self.home/'hs.sock').exists() and await asyncio.wait_for(
                        headscale.probe(private, '/health', tls), 1):
                    break
            except (OSError, asyncio.TimeoutError):
                pass
            await asyncio.sleep(.1)
        else:
            raise RuntimeError('control startup timed out')
        if not await asyncio.wait_for(headscale.probe(private, '/derp/probe', tls), 2):
            raise RuntimeError('DERP unavailable')
        if not await asyncio.to_thread(headscale.stun_ready, stun):
            raise RuntimeError('STUN unavailable')

        async def cli(*command):
            child = await asyncio.create_subprocess_exec(
                *args, '--output', 'json', *command, cwd=self.home, env=env,
                stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL)
            try:
                raw, _ = await asyncio.wait_for(child.communicate(), 3)
            finally:
                if child.returncode is None:
                    child.kill()
                    await child.wait()
            if child.returncode:
                raise RuntimeError('control command failed')
            return json.loads(raw)

        user = str((await cli('users', 'create', 'touchlab'))['id'])
        if not user.isdigit():
            raise RuntimeError('invalid owner')

        async def enroll():
            item = await cli('preauthkeys', 'create', '--user', user, '--expiration', '5m', '--ephemeral')
            if item.get('reusable') or not item.get('ephemeral') or not re.fullmatch(
                    '[A-Za-z0-9_-]{16,192}', item.get('key', '')):
                raise RuntimeError('invalid ephemeral enrollment')
            return item['key']

        host, pad = await enroll(), await enroll()
        if host == pad:
            raise RuntimeError('duplicate enrollment')
        pin = headscale.cert_pin(self.home)
        server_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_tls.minimum_version = ssl.TLSVersion.TLSv1_2
        server_tls.load_cert_chain(self.home/'server.crt', self.home/'server.key')

        async def filtered(reader, writer):
            task = asyncio.current_task()
            if len(self.peers) >= 32 or self.front is None:
                writer.close()
                return
            self.peers.add(task)
            try:
                # Only /key, the Noise upgrade, and authenticated DERP reach
                # the per-room loopback server. No paths to its management API.
                await headscale.bridge(reader, writer, private, tls, filtered=True, endpoint=True)
            finally:
                self.peers.discard(task)
                writer.close()

        self.front = await asyncio.start_server(
            filtered, self.bind, self.port, family=socket.AF_INET, ssl=server_tls,
            ssl_handshake_timeout=4, ssl_shutdown_timeout=1, limit=8192, backlog=32)
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.udp.setblocking(False)
        self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2 * 1024 * 1024)
        self.udp.bind((self.bind, self.port))
        purpose = b'touchlab/udp/v1/' + pin.encode('ascii')
        self.relay = relay_listener.Relay(*(hmac.digest(k.encode('ascii'), purpose, 'sha256')
                                            for k in (host, pad)))
        loop = asyncio.get_running_loop()
        loop.add_reader(self.udp, relay_listener.serve_datagrams, loop, self.udp, self.relay)

        def expire():
            self.relay.cache.expire(loop.time())
            self.expiry = loop.call_later(relay_listener.CACHE_TTL / 2, expire)

        expire()
        return pin, self.port, host, pad

    def healthy(self):
        return (self.server is not None and self.server.returncode is None and
                self.front is not None and self.front.is_serving() and self.udp is not None)

    async def close(self):
        if self.expiry:
            self.expiry.cancel()
        if self.udp:
            asyncio.get_running_loop().remove_reader(self.udp)
            self.udp.close()
            self.udp = None
        self.relay = None
        front, self.front = self.front, None
        if front:
            front.close()
        peers = tuple(self.peers)
        for task in peers:
            task.cancel()
        await asyncio.gather(*peers, return_exceptions=True)
        if front:
            await front.wait_closed()
        if self.server and self.server.returncode is None:
            await headscale.stop(self.server)
        self.temp.cleanup()
