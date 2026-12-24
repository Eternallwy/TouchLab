#!/usr/bin/env python3
"""Single-room TLS enrollment and leases. No application keys or text."""
import argparse
import asyncio
import hashlib
import hmac
from http import HTTPStatus
import ipaddress
import json
import logging
import os
from pathlib import Path
import re
import secrets
import signal
import ssl
import stat
import time

if __package__:
    from .pairing_mesh import MeshRoom
    from .relay_listener import Budget
else:
    from pairing_mesh import MeshRoom
    from relay_listener import Budget


TTL = {'invited': 120, 'claimed': 60, 'active': 60}
ROOM_LIMIT = 15 * 60
TOKEN = re.compile(r'[A-Za-z0-9_-]{43}')
ROOM_ID = re.compile(r'[A-Za-z0-9_-]{22}')
OPERATIONS = {'create', 'claim', 'activate', 'renew', 'end', 'status'}


class Rooms:
    """Serialize transitions. An expired backend is closed before its successor starts."""
    def __init__(self, host_token, factory, clock=time.monotonic):
        if not TOKEN.fullmatch(host_token):
            raise ValueError('invalid enrollment')
        self._host = host_token
        self.factory, self.clock = factory, clock
        self.lock = asyncio.Lock()
        self.backend = self.ticket_hash = self.pending = self.room = None
        self.phase = 'idle'
        self.expires = self.deadline = 0
        self.creates = Budget(1 / 10, 3)
        self.requests = Budget(20, 60)
        self.created = self.claimed = self.expired = 0

    async def _close(self):
        backend, self.backend = self.backend, None
        self.room = self.ticket_hash = self.pending = None
        self.phase = 'idle'
        if backend:
            await backend.close()

    async def close(self):
        async with self.lock:
            await self._close()

    async def _sweep(self):
        if self.backend and (self.clock() >= self.expires or not self.backend.healthy()):
            self.expired += 1
            await self._close()

    async def sweep(self):
        async with self.lock:
            await self._sweep()

    async def handle(self, action, token, body):
        if action not in OPERATIONS or not isinstance(body, dict):
            return 400, {}
        if not isinstance(token, str) or not TOKEN.fullmatch(token):
            return 401, {}
        if action != 'claim' and not hmac.compare_digest(self._host, token):
            return 401, {}
        if action in ('create', 'status'):
            if body:
                return 400, {}
        elif (set(body) != {'room'} or not isinstance(body['room'], str)
              or not ROOM_ID.fullmatch(body['room'])):
            return 400, {}
        async with self.lock:
            await self._sweep()
            if action == 'status':
                return 200, dict(phase=self.phase, created=self.created, claimed=self.claimed,
                                 expired=self.expired)
            if action == 'create':
                if self.backend:
                    return 409, {}
                if not self.creates.allow(self.clock()):
                    return 429, {}
                self.backend = self.factory()
                try:
                    pin, port, host, pad = await asyncio.wait_for(self.backend.start(), 16)
                except BaseException:
                    await self._close()
                    raise
                self.room, ticket = secrets.token_urlsafe(16), secrets.token_urlsafe(32)
                self.ticket_hash = hashlib.sha256(ticket.encode('ascii')).digest()
                self.phase = 'invited'
                now = self.clock()
                self.expires, self.deadline = now + TTL[self.phase], now + ROOM_LIMIT
                self.pending = dict(room=self.room, pin=pin, port=port, key=pad)
                self.created += 1
                return 200, dict(room=self.room, ticket=ticket, pin=pin, port=port,
                                 key=host, ttl=TTL[self.phase])
            if action == 'claim' and not self.requests.allow(self.clock()):
                return 429, {}
            if not self.room or not hmac.compare_digest(body['room'], self.room):
                return 410, {}
            if action == 'end':
                await self._close()
                return 200, {'ttl': 0}
            if action == 'claim':
                if self.phase != 'invited':
                    return 410, {}
                if not hmac.compare_digest(self.ticket_hash, hashlib.sha256(token.encode('ascii')).digest()):
                    return 401, {}
                self.ticket_hash = None
                self.phase = 'claimed'
                result, self.pending = self.pending, None
                self.claimed += 1
            else:
                if self.phase != ('claimed' if action == 'activate' else 'active'):
                    return 409, {}
                self.phase = 'active'
                result = {}
            now = self.clock()
            remaining = min(TTL[self.phase], int(self.deadline - now))
            if remaining <= 0:
                self.expired += 1
                await self._close()
                return 410, {}
            self.expires = now + remaining
            return 200, dict(result, ttl=remaining)


def unique_fields(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError('invalid object')
    return value


async def parse_request(reader):
    # One request per connection. No proxying, redirects, cookies, URL
    # parameters, chunking or server-generated HTML error pages.
    header = await reader.readuntil(b'\r\n\r\n')
    line, *fields = header[:-4].split(b'\r\n')
    route = re.fullmatch(rb'POST /v1/([a-z]+) HTTP/1\.1', line)
    if not route or len(header) > 8192:
        raise ValueError('invalid route')
    values = {}
    for field in fields:
        name, sep, value = field.partition(b':')
        name = name.lower()
        if not sep or not re.fullmatch(rb'[a-z0-9_-]+', name) or name in values:
            raise ValueError('invalid header')
        values[name] = value.strip()
    if (b'transfer-encoding' in values or b'content-encoding' in values or b'expect' in values
            or not values.get(b'host') or not re.fullmatch(rb'[1-9][0-9]{0,2}', values.get(b'content-length', b''))
            or values.get(b'content-type', b'').lower() not in
            (b'application/json', b'application/json; charset=utf-8', b'application/json;charset=utf-8')):
        raise ValueError('invalid request')
    token = values.get(b'authorization', b'').decode('ascii')
    token = token[7:] if token.startswith('Bearer ') else ''
    length = int(values[b'content-length'])
    if length > 128:
        raise ValueError('oversized body')
    body = json.loads((await reader.readexactly(length)).decode('ascii'), object_pairs_hook=unique_fields)
    return route[1].decode('ascii'), token, body


class API:
    def __init__(self, rooms):
        self.rooms = rooms
        self.requests = set()
        self.budget = Budget(40, 80)
        self.closed = False

    async def serve(self, reader, writer):
        task = asyncio.current_task()
        if self.closed or len(self.requests) >= 24:
            writer.close()
            return
        self.requests.add(task)
        try:
            try:
                if self.budget.allow(time.monotonic()):
                    action, token, body = await asyncio.wait_for(parse_request(reader), 4)
                    code, data = await self.rooms.handle(action, token, body)
                else:
                    code, data = 429, {}
            except (ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
                code, data = 400, {}
            except Exception:
                code, data = 503, {}
            payload = json.dumps(data, separators=(',', ':')).encode('ascii')
            writer.write((f'HTTP/1.1 {code} {HTTPStatus(code).phrase}\r\n'
                          'Content-Type: application/json\r\nConnection: close\r\n'
                          'Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n'
                          f'Content-Length: {len(payload)}\r\n\r\n').encode('ascii') + payload)
            await asyncio.wait_for(writer.drain(), 2)
        except (OSError, asyncio.TimeoutError):
            pass
        finally:
            self.requests.discard(task)
            writer.close()

    async def close(self):
        self.closed = True
        await asyncio.gather(*tuple(self.requests), return_exceptions=True)
        await self.rooms.close()


def private_file(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077 or info.st_nlink != 1:
        raise ValueError('private file required')
    return path


def server_tls(cert, key):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert, private_file(key))
    context.set_alpn_protocols(['http/1.1'])
    return context


async def run(options):
    os.umask(0o077)
    ip = ipaddress.IPv4Address(options.public_ip)
    if not ip.is_global or ip.is_multicast or str(ip) != options.public_ip:
        raise ValueError('public IPv4 required')
    if options.api_port == options.mesh_port or not all(
            p == 443 or 1024 <= p <= 65535 for p in (options.api_port, options.mesh_port)):
        raise ValueError('different ports required')
    if not options.headscale.is_absolute() or not options.runtime.is_absolute():
        raise ValueError('absolute paths required')
    runtime = options.runtime.lstat()
    if not stat.S_ISDIR(runtime.st_mode) or runtime.st_mode & 0o077 or runtime.st_uid != os.geteuid():
        raise ValueError('private runtime directory required')
    token = private_file(options.host_token).read_text().rstrip('\n')
    rooms = Rooms(token, lambda: MeshRoom(options.headscale, options.runtime, str(ip),
                                           options.mesh_port, '0.0.0.0'))
    api = API(rooms)
    stopped = asyncio.Event()
    for signum in (signal.SIGINT, signal.SIGTERM):
        asyncio.get_running_loop().add_signal_handler(signum, stopped.set)
    try:
        async with await asyncio.start_server(
                api.serve, '0.0.0.0', options.api_port, ssl=server_tls(options.cert, options.key),
                ssl_handshake_timeout=4, ssl_shutdown_timeout=1, limit=8192, backlog=32):
            while not stopped.is_set():
                await rooms.sweep()
                await asyncio.sleep(.25)
    finally:
        await api.close()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--public-ip', required=True)
    parser.add_argument('--api-port', type=int, default=8443)
    parser.add_argument('--mesh-port', type=int, default=8444)
    for option in ('cert', 'key', 'host-token', 'runtime', 'headscale'):
        parser.add_argument('--' + option, type=Path, required=True)
    logging.disable(logging.CRITICAL)
    try:
        asyncio.run(run(parser.parse_args()))
    except Exception:
        raise SystemExit('TouchLab pairing service unavailable. Check local configuration and ports.') from None
