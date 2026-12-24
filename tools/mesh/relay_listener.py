"""Single-session TouchLab relay. Activated by systemd or a private SSH pipe."""
import asyncio
from collections import OrderedDict
from contextlib import closing, nullcontext
import hmac
import os
import pwd
import re
import socket
import struct
import sys


HEADER = struct.Struct('!4sBBQ')
TAG = 16
MAX_PACKET = HEADER.size + 1188 + TAG
IDLE = 4.0
WINDOW = 1024
WINDOW_MASK = (1 << WINDOW) - 1
REPAIR = struct.Struct('!QQ')
CACHE_TTL = .100
CACHE_BYTES = 384 * 1024
CACHE_PACKETS = 384
SERVICE_SOCKET = '/run/touchlab-relay.sock'


class VideoCache:
    """One copy of a recent, fully authenticated host video envelope per seq."""
    def __init__(self):
        self.items = OrderedDict()
        self.size = 0

    def expire(self, now):
        while self.items:
            stamp, _ = next(iter(self.items.values()))
            if (stamp + CACHE_TTL > now and self.size <= CACHE_BYTES
                    and len(self.items) <= CACHE_PACKETS):
                break
            self.size -= len(self.items.popitem(last=False)[1][1])

    def remember(self, seq, now, packet):
        self.items[seq] = (now, packet)
        self.size += len(packet)
        self.expire(now)

    def take(self, seq):
        item = self.items.pop(seq, None)
        if item is not None:
            self.size -= len(item[1])
            return item[1]


class Budget:
    def __init__(self, per_second, burst):
        self.rate, self.burst, self.credit = per_second, burst, burst
        self.updated = 0.0

    def allow(self, now):
        self.credit = min(self.burst, self.credit + (now - self.updated) * self.rate)
        self.updated = now
        if self.credit < 1:
            return False
        self.credit -= 1
        return True


class Endpoint:
    def __init__(self, key, host):
        self.key = key
        self.address = None
        self.last = -IDLE
        self.verified = False
        self.challenges = {}
        self.high, self.seen = 0, 0
        self.holes, self.late, self.limited = 0, 0, 0
        self.flow_last = None
        self.gap, self.packets, self.sent = 0.0, 0, 0
        # Large video bursts must not borrow the control or discovery quota.
        self.probes = Budget(48, 24)
        self.control = Budget(512, 128)
        self.video = Budget(4096, 384) if host else Budget(512, 128)

    def accept_sequence(self, seq):
        # Bound every shift, including authenticated jumps near uint64 max.
        if seq > self.high:
            self.seen = ((self.seen << min(WINDOW, seq - self.high)) & WINDOW_MASK) | 1
            self.high = seq
            return True
        offset = self.high - seq
        if offset >= WINDOW or self.seen & (1 << offset):
            return False
        self.seen |= 1 << offset
        return True

    def challenge(self, token, now):
        # Only the peer's fresh probe, sent to the registered socket, proves
        # return reachability. No payload is forwarded there until it echoes.
        if len(self.challenges) >= 32:
            self.challenges.pop(next(iter(self.challenges)))
        self.challenges[token] = now + IDLE


class Relay:
    def __init__(self, host, pad):
        self.sides = (Endpoint(host, True), Endpoint(pad, False))
        self.failures = 0
        self.cache = VideoCache()
        self.requests = Budget(80, 10)
        self.repairs = Budget(96, 16)
        self.asked = self.hits = self.repaired = self.promoted = 0
        self.overflows = self.drops = self.peak_us = 0

    def report(self, fd):
        host, pad = self.sides
        if not (host.packets or pad.packets):
            return
        fields = (round(1000 * host.gap), round(1000 * pad.gap), host.packets, pad.packets,
                  host.sent, pad.sent, self.failures)
        edge = (host.holes, host.late, pad.holes, pad.late, host.limited, pad.limited,
                self.drops, self.asked, self.hits, self.repaired, self.promoted, self.peak_us)
        for side in self.sides:
            # Keep the previous receive time across ticks, including silent ones.
            side.gap, side.packets, side.sent = 0.0, 0, 0
            side.holes = side.late = side.limited = 0
        self.failures = 0
        self.asked = self.hits = self.repaired = self.promoted = 0
        self.drops = self.peak_us = 0
        try:
            # One small atomic write to the nonblocking SSH pipe. Drop this
            # sample if full, never queue diagnostics behind real-time traffic.
            report = 'UDP_FLOW ' + ' '.join(map(str, fields)) + '\n'
            if any(edge):
                report += 'UDP_EDGE ' + ' '.join(map(str, edge)) + '\n'
            os.write(fd, report.encode('ascii'))
        except OSError:
            pass

    def forward(self, packet, address, now, repairs=None):
        if not HEADER.size + TAG + 16 <= len(packet) <= MAX_PACKET:
            return
        magic, role, kind, seq = HEADER.unpack_from(packet)
        if magic != b'TLU1' or role not in (1, 2) or not seq:
            return
        sender, peer = self.sides[role - 1], self.sides[2 - role]
        size = len(packet) - HEADER.size - TAG
        if kind == 1 and (size == 68 or (role == 2 and size == 88)):
            budget = sender.control
        elif kind == 2 and (size == 68 or (role == 1 and 68 <= size <= 1188)):
            budget = sender.video
        elif kind in (3, 4) and size == 16:
            budget = sender.probes
        elif role == 2 and kind == 5 and size == REPAIR.size and repairs is not None:
            budget = self.requests
        else:
            return
        body = packet[:-TAG]
        if not hmac.compare_digest(hmac.digest(sender.key, body, 'sha256')[:TAG], packet[-TAG:]):
            return
        binding = now - sender.last >= IDLE
        if binding:
            if kind != 3 or seq <= sender.high:
                return
        elif sender.address != address:
            return
        active = now - peer.last < IDLE
        if active and address == peer.address:
            return
        if kind == 4 and (not active or sender.challenges.get(body[HEADER.size:], 0) <= now):
            return
        if kind == 5:
            if not (active and sender.verified and peer.verified):
                return
            base, mask = REPAIR.unpack_from(body, HEADER.size)
            if not base or not mask or bin(mask).count('1') > 8 or base + mask.bit_length() > 1 << 64:
                return
        old = sender.high
        if not sender.accept_sequence(seq):
            return
        if not binding and sender.verified and peer.verified:
            sender.holes += min(WINDOW, max(0, seq - old - 1))
            sender.late += int(seq < old)
        if not budget.allow(now):
            sender.limited += 1
            return
        if binding:
            self.cache = VideoCache()
            sender.address = address
            sender.verified = False
            sender.challenges.clear()
            peer.challenges.clear()
        sender.last = now
        if kind == 4:
            del sender.challenges[body[HEADER.size:]]
            sender.verified = True
        if sender.verified and peer.verified:
            if sender.flow_last is not None:
                sender.gap = max(sender.gap, now - sender.flow_last)
            sender.flow_last = now
            sender.packets += 1
        if not active:
            return
        if kind == 5:
            # Never route this request to the Mac. The signed destination is
            # fixed to this verified Pad, with one retry per cached video packet.
            self.cache.expire(now)
            while mask:
                bit = mask & -mask
                mask ^= bit
                self.asked += 1
                seq = base + bit.bit_length() - 1
                if seq not in self.cache.items:
                    continue
                if not self.repairs.allow(now):
                    sender.limited += 1
                    continue
                repairs.append((sender.address, self.cache.take(seq)))
                self.hits += 1
            return
        if kind == 3:
            peer.challenge(body[HEADER.size:], now)
        elif kind != 4 and not peer.verified:
            return
        # The inner datagram stays opaque. Neither side can specify a target.
        data = body + hmac.digest(peer.key, body, 'sha256')[:TAG]
        if role == 1 and kind == 2 and sender.verified:
            self.cache.remember(seq, now, data)
        return peer.address, data


def serve_datagrams(loop, sock, relay, overflow=None):
    # Only defer host video for this nonblocking batch. Control, Pad feedback
    # and probes cut ahead without coalescing timers or a cross-batch queue.
    video, repairs = [], []

    def send(delivery, role, retry=False):
        target, data = delivery
        try:
            sent = sock.sendto(data, target)
        except OSError:
            sent = 0
        if relay.sides[0].verified and relay.sides[1].verified:
            if sent == len(data):
                relay.sides[role - 1].sent += sent
                if retry:
                    relay.repaired += 1
            else:
                relay.failures += 1

    start = None
    for _ in range(32):
        try:
            if overflow is None:
                packet, source = sock.recvfrom(MAX_PACKET + 1)
            else:
                packet, anc, _, source = sock.recvmsg(MAX_PACKET + 1, socket.CMSG_SPACE(4))
                for level, kind, value in anc:
                    if relay and level == socket.SOL_SOCKET and kind == overflow and len(value) == 4:
                        count, = struct.unpack('=I', value)
                        relay.drops += (count - relay.overflows) & 0xffffffff
                        relay.overflows = count
        except OSError:
            break
        if relay is None:
            continue
        now = loop.time()
        if start is None:
            start = now
        delivery = relay.forward(packet, source, now, repairs)
        if delivery:
            if packet[4:6] == b'\x01\x02':
                video.append(delivery)
            else:
                relay.promoted += int(bool(video))
                send(delivery, packet[4])
    for delivery in repairs:
        send(delivery, 1, True)
    for delivery in video:
        send(delivery, 1)
    if start is not None:
        relay.peak_us = max(relay.peak_us, round((loop.time() - start) * 1e6))


async def copy(source, dest):
    while data := await source.read(32768):
        dest.write(data)
        await dest.drain()


async def serve(public, local, lifetime, mode=None, *, bind_host='0.0.0.0', activated=False):
    if (public != 443 and not 1024 <= public <= 65535) or not 49152 <= local <= 65535 or public == local:
        raise ValueError('invalid port')
    if mode not in (None, 'udp'):
        raise ValueError('invalid relay mode')
    loop = asyncio.get_running_loop()
    ended = asyncio.Event()
    control = sys.stdin.fileno()
    pending = bytearray()
    relay = None
    report_timer = None
    expiry = None
    active = set()

    def report_flow(fd):
        nonlocal report_timer
        relay.report(fd)
        report_timer = loop.call_later(1, report_flow, fd)

    def expire_video():
        nonlocal expiry
        relay.cache.expire(loop.time())
        expiry = loop.call_later(CACHE_TTL / 2, expire_video)

    def receive_keys():
        nonlocal relay, report_timer
        if mode != 'udp' or relay is not None:
            ended.set()
            return
        try:
            data = os.read(control, 131)
        except OSError:
            ended.set()
            return
        pending.extend(data)
        if not data or len(pending) > 130:
            ended.set()
            return
        if len(pending) < 130 and b'\n' not in pending:
            return
        match = re.fullmatch(rb'([0-9a-f]{64}) ([0-9a-f]{64})\n', pending)
        if match is None or match[1] == match[2]:
            ended.set()
            return
        relay = Relay(*(bytes.fromhex(item.decode('ascii')) for item in match.groups()))
        pending.clear()
        print('UDP_LISTENER_READY', flush=True)
        fd = sys.stdout.fileno()
        os.set_blocking(fd, False)
        report_timer = loop.call_later(1, report_flow, fd)
        expire_video()

    async def pipe(reader, writer):
        streams = [writer]
        tasks = []
        try:
            # Only TLS records, never HTTP forwarding or a client-supplied target.
            if await asyncio.wait_for(reader.readexactly(2), 4) != b'\x16\x03':
                return
            backend, output = await asyncio.wait_for(asyncio.open_connection('127.0.0.1', local), 3)
            streams.append(output)
            output.write(b'\x16\x03')
            tasks = [asyncio.create_task(copy(reader, output)), asyncio.create_task(copy(backend, writer))]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError):
            pass
        finally:
            for item in streams:
                item.close()
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    def accepted(reader, writer):
        if len(active) >= 16:
            writer.close()
            return
        task = asyncio.create_task(pipe(reader, writer))
        active.add(task)
        task.add_done_callback(active.discard)

    udp_socket = (closing(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                  if mode == 'udp' else nullcontext())
    with udp_socket as udp, socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((bind_host, public))
        if udp is not None:
            udp.bind((bind_host, public))
            udp.setblocking(False)
            udp.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024 * 1024)
            overflow = None
            if sys.platform == 'linux':
                # Linux reports the per-socket cumulative kernel drop count.
                try:
                    option = getattr(socket, 'SO_RXQ_OVFL', 40)
                    udp.setsockopt(socket.SOL_SOCKET, option, 1)
                    overflow = option
                except OSError:
                    pass
        if os.geteuid() == 0:
            account = pwd.getpwnam('nobody')
            os.setgroups([])
            os.setgid(account.pw_gid)
            os.setuid(account.pw_uid)
        if os.geteuid() == 0:
            raise RuntimeError('listener needs unprivileged user')
        async with await asyncio.start_server(accepted, sock=sock, backlog=16):
            loop.add_reader(control, receive_keys)
            if udp is not None:
                loop.add_reader(udp, lambda: serve_datagrams(loop, udp, relay, overflow))
            try:
                print('TLS_SERVICE_READY' if activated else 'TLS_LISTENER_READY', flush=True)
                await asyncio.wait_for(ended.wait(), min(lifetime, 900))
            except asyncio.TimeoutError:
                pass
            finally:
                loop.remove_reader(control)
                if report_timer is not None:
                    report_timer.cancel()
                if expiry is not None:
                    expiry.cancel()
                if udp is not None:
                    loop.remove_reader(udp)
    for task in active:
        task.cancel()
    await asyncio.gather(*active, return_exceptions=True)


async def activated_session():
    # systemd accepts only local connections on a root-only Unix socket.
    # No target host, listener choice or executable comes from the caller.
    with socket.fromfd(0, socket.AF_UNIX, socket.SOCK_STREAM) as control:
        if control.getsockname() != SERVICE_SOCKET:
            raise ValueError('unexpected control socket')
        control.setblocking(False)
        hello = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(control, 32), 4)
        while len(hello) < 10:
            chunk = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(control, 32), 1)
            if not chunk:
                return
            hello += chunk
        record = re.fullmatch(rb'([0-9]{5}) (115|900)\n', hello)
        if record:
            await serve(443, int(record[1]), int(record[2]), 'udp', activated=True)


if __name__ == '__main__':
    if sys.argv[1:] == ['--activated']:
        asyncio.run(activated_session())
    else:
        asyncio.run(serve(*map(int, sys.argv[1:4]), *sys.argv[4:]))
