"""Explicit Pad 6 Pro routing test. Never launches a desktop or sends input.

Only ADB stdin carries the disposable enrollment and the synthetic markers to
the installed Pad helper. No network interfaces or ports are forwarded. This
measures the ADB shell network context, not app UI/performance.
"""
import base64
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import re
import secrets
import select
import subprocess as sp
import sys
import time

from roundtrip import BINARY, shutdown, stats, take, udp, udp_status, write_line


def pad_command():
    digest = hashlib.sha256(BINARY.with_name('libtouchmesh.so').read_bytes()).hexdigest()
    # Validate the exact installed network component before taking input.
    return ['adb','-d','shell','-T', '''set -eu
test "$(getprop ro.product.model)" = 23046RP50C
test "$(getprop ro.product.device)" = liuqin
apk=$(pm path dev.leo.touchlab)
dir=${apk%/*}
lib=${dir#package:}/lib/arm64/libtouchmesh.so
test "$(sha256sum "$lib" |cut -d" " -f1)" = "''' + digest + '''"
export TMPDIR=/data/local/tmp
export TOUCHLAB_PROBE_STATS=1
export TOUCHLAB_SESSION=1
echo MATCH
exec "$lib"''']


def process(stack, command, *, env=None):
    p=stack.enter_context(sp.Popen(command,stdin=sp.PIPE,stdout=sp.PIPE,
                                  stderr=sp.DEVNULL,bufsize=0,env=env))
    def stop():
        if p.poll() is None:
            p.stdin.close()
            try:
                p.wait(timeout=2)
            except sp.TimeoutExpired:
                p.kill()
                p.wait()
    stack.callback(stop)
    return p


def expect_session(node, expected, deadline):
    # The unbuffered pipes also carry complete, atomic stats groups. Bound
    # each byte read so a partial adb line cannot outlive the probe deadline.
    while True:
        line = bytearray()
        while not line.endswith(b'\n'):
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([node.stdout], [], [], remaining)[0]:
                raise SystemExit('ordered session timeout')
            byte = node.stdout.read(1)
            if not byte or len(line) >= 256:
                raise SystemExit('invalid ordered session response')
            line.extend(byte)
        if line == expected:
            return
        if not re.fullmatch(rb'(?:STATS|UDPSTATS|ROUTE|P2P)(?: [0-9]{1,19}){3,9}\n', line):
            raise SystemExit('ordered session mismatch')


def check_session(mac, pad):
    # Opaque ciphertext-sized markers only. Different lengths make a
    # reflection distinguishable even with a deterministic test RNG.
    deadline = time.monotonic() + 5
    for sender, receiver, size in ((pad, mac, 64), (mac, pad, 96)):
        marker = 'SESSION ' + base64.b64encode(secrets.token_bytes(size)).decode('ascii')
        write_line(sender, marker)
        expect_session(receiver, (marker + '\n').encode('ascii'), deadline)
    print('ORDERED pad_to_mac=1 mac_to_pad=1', flush=True)


class Probe:
    """One lane, pinned to the Mac helper's loopback source for this trial."""
    def __init__(self, sock, client, padding):
        self.sock, self.client, self.padding = sock, client, padding
        self.sock.setblocking(False)
        self.source = None
        self.old_requests, self.old_responses = set(), set()
        self.retries = 0

    def begin(self, now):
        self.marker = secrets.token_bytes(68)
        self.response = self.marker + secrets.token_bytes(self.padding)
        self.buffer = bytearray()
        self.replied = self.done = False
        self.attempts = 0
        self.send(now)

    def send(self, now):
        # Keep the same challenge per round. A late response to the first
        # attempt can finish this round once, never a subsequent round.
        if self.client.stdin.write(self.marker) != len(self.marker):
            raise SystemExit('short Pad marker write')
        if self.attempts:
            self.retries += 1
        self.attempts += 1
        self.retry_at = now + 1 if self.attempts < 3 else float('inf')

    def echo(self):
        try:
            data, source = self.sock.recvfrom(1500)
        except BlockingIOError:
            return
        if source[0] != '127.0.0.1' or (self.source is not None and source != self.source):
            raise SystemExit('unexpected local source')
        if data in self.old_requests:
            return
        if data != self.marker:
            raise SystemExit('unexpected local marker')
        self.source = source
        self.sock.sendto(self.response, source)
        self.replied = True

    def receive(self):
        # adb stdout is a byte stream. Retain partial reads across poll and
        # retry boundaries and validate the entire response, including padding.
        chunk = self.client.stdout.read(len(self.response)-len(self.buffer))
        if not chunk:
            raise SystemExit('Pad loopback ended')
        self.buffer.extend(chunk)
        if len(self.buffer) < len(self.response):
            return
        data = bytes(self.buffer)
        self.buffer.clear()
        if data in self.old_responses:
            return
        if not self.replied or data != self.response:
            raise SystemExit('response mismatch')
        self.old_requests.add(self.marker)
        self.old_responses.add(self.response)
        self.done = True


def sample(sockets, clients):
    # Both lanes share the original four-second deadline. A loss on one
    # must not block responding on the other or inflate its retry count.
    control = Probe(sockets[0], clients[0], 0)
    video = Probe(sockets[1], clients[1], 1120)
    started = time.monotonic()
    try:
        for n in range(30):
            now = time.monotonic()
            deadline = min(now+4, started+33)
            if now >= deadline:
                raise SystemExit('Pad sample limit reached')
            pending = [control, video]
            for lane in pending:
                lane.begin(now)
            while pending:
                now = time.monotonic()
                if now >= deadline:
                    raise SystemExit('Pad loopback response timeout')
                for lane in pending:
                    if now >= lane.retry_at:
                        lane.send(now)
                wake = min(deadline, *(lane.retry_at for lane in pending))
                inputs = [fd for lane in pending for fd in (lane.sock, lane.client.stdout)]
                ready = select.select(inputs, [], [], max(0, wake-time.monotonic()))[0]
                if time.monotonic() >= deadline:
                    raise SystemExit('Pad loopback response timeout')
                for lane in pending:
                    if lane.sock in ready:
                        lane.echo()
                    if lane.client.stdout in ready:
                        lane.receive()
                pending = [lane for lane in pending if not lane.done]
            if n in (0,9,19,29):
                print('ECHO',n+1,round(time.monotonic()-started,2),flush=True)
            if time.monotonic()-started>33:
                raise SystemExit('Pad sample limit reached')
            time.sleep(max(0,started+(n+1)*.6-time.monotonic()))
    finally:
        print(f'RETRIES control={control.retries} video={video.retries}', flush=True)


def run(settings, burst=False, *, loaded=False):
    if loaded and not burst:
        raise SystemExit('video load requires a burst trial')
    if burst and (len(settings)!=7 or settings[-1] not in ('ip','udp')):
        raise SystemExit('burst requires a self-hosted automatic TLS trial')
    if len(settings)!=7 or settings[0]!='wan-auto' or (settings[1]!='443' and settings[6] not in ('ip','udp')):
        raise SystemExit('requires an automatic TLS trial')
    with ExitStack() as stack:
        sockets=[stack.enter_context(udp()) for _ in range(2)]
        mac=process(stack,[BINARY],env={**os.environ, 'TOUCHLAB_SESSION':'1'})
        stack.callback(shutdown,mac)
        write_line(mac,' '.join(['host',*settings[:5],settings[6]]))
        for name,sock in zip(['CONTROL','VIDEO'],sockets):
            write_line(mac,name+' '+str(sock.getsockname()[1]))
        take(mac,'UP',22)
        pad=process(stack,pad_command())
        take(pad,'MATCH',7)
        stack.callback(shutdown,pad)
        write_line(pad,' '.join(['pad',*settings[:4],settings[5],settings[6]]))
        take(pad,'UP',22)
        print('PAD_REGISTERED',flush=True)
        for side,node in [('PAD',pad),('MAC',mac)]:
            line=take(node,'DISCOVERY ',45)
            if not re.fullmatch(r'DISCOVERY (0 0|1 [01])',line):
                raise SystemExit('invalid discovery flags')
            print(side,line,flush=True)
            if settings[-1]=='udp':
                udp_status(side,node)
        take(mac,'READY 0 0',2)
        ready=take(pad,'READY ',2)
        if not re.fullmatch(r'READY [0-9]{1,5} [0-9]{1,5}',ready):
            raise SystemExit('invalid loopback channels')
        ports=list(map(int,ready.split()[1:]))
        if len(set(ports))!=2 or not all(0<p<=65535 for p in ports):
            raise SystemExit('invalid loopback ports')
        check_session(mac, pad)
        clients=[process(stack,['adb','-d','shell','-T','toybox','nc','-4','-n','-u',
                                '-W','6','127.0.0.1',str(port)]) for port in ports]
        if burst:
            from pad_burst import burst as pressure_test
            for client in clients:
                os.set_blocking(client.stdin.fileno(), False)
            pressure_test(sockets, clients, loaded=loaded)
        else:
            sample(sockets, clients)
        for side,node in [('MAC',mac),('PAD',pad)]:
            shutdown(node)
            line=stats(side,node)
            match=re.fullmatch(side+r'_MESH direct=(\d+) relay=(\d+) other=(\d+)',line)
            if not match:
                raise SystemExit('missing traffic counts')
            direct,relay,other=map(int,match.groups())
            if direct+relay<30*2*68 or other:
                raise SystemExit('unexpected traffic counts')
            print(line,flush=True)
        if not burst:
            print('PACKETS control=30 video=30',flush=True)


if __name__=='__main__':
    if sys.argv[1:] not in ([], ['--burst'], ['--burst-6mbps']):
        raise SystemExit('unexpected Pad routing test option')
    run(Path(os.environ['TOUCHLAB_MESH_FILE']).read_text().split(),
        bool(sys.argv[1:]) or os.environ.get('TOUCHLAB_PAD_BURST')=='1',
        loaded=sys.argv[1:]==['--burst-6mbps'])
