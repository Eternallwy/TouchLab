"""Optional random-only, two-channel trial. RTT includes both USB shell legs."""
import math
import secrets
import select
import time


DURATION = 36
INTERVAL = 1 / 32
DRAIN = 1.5


class Lane:
    def __init__(self, sock, client, video, start, *, loaded=False):
        self.sock, self.client = sock, client
        self.sock.setblocking(False)
        self.source = None
        self.size = 1188 if video else 68
        # 32 markers/s × 20 independent 1188-byte replies ≈ 6.08 Mbps.
        # Keep the upstream markers and the control lane identical.
        self.copies = (20 if loaded else 2) if video else 1
        self.requests = {}
        self.arrived = set()
        self.responses = {}
        self.received = set()
        self.duplicate_in = self.duplicate_out = self.skipped = 0
        self.buffer = bytearray()
        self.rtt = []
        self.stop = start + DURATION
        self.mac_last = self.last = self.fresh_last = start
        self.mac_gap = self.gap = self.fresh_gap = self.fresh_id = 0

    def send(self):
        marker = secrets.token_bytes(68)
        now = time.monotonic()
        try:
            n = self.client.stdin.write(marker)
        except BlockingIOError:
            n = None
        if n is None:  # Never queue a catch-up burst into adb stdin.
            self.skipped += 1
            return
        if n != len(marker):
            raise SystemExit('short Pad marker write')
        self.requests[marker] = (len(self.requests)+1, now)

    def echo(self):
        try:
            marker, source = self.sock.recvfrom(1500)
        except BlockingIOError:
            return
        if source[0] != '127.0.0.1' or (self.source is not None and self.source != source):
            raise SystemExit('unexpected local source')
        if marker not in self.requests:
            raise SystemExit('unexpected local marker')
        self.source = source
        if marker in self.arrived:
            self.duplicate_in += 1
            return
        self.arrived.add(marker)
        now = min(self.stop, time.monotonic())
        self.mac_gap = max(self.mac_gap, now-self.mac_last)
        self.mac_last = now
        # Each video reply is independently identifiable, even when reversed
        # in transit. Respond once per unique challenge, never per duplicate.
        for _ in range(self.copies):
            data = marker + secrets.token_bytes(self.size-68)
            self.sock.sendto(data, source)
            self.responses[data] = self.requests[marker]

    def receive(self):
        chunk = self.client.stdout.read(65536)
        if not chunk:
            raise SystemExit('Pad loopback ended')
        self.buffer.extend(chunk)
        now = time.monotonic()
        t = min(self.stop, now)
        while len(self.buffer) >= self.size:
            data = bytes(self.buffer[:self.size])
            del self.buffer[:self.size]
            if data not in self.responses:
                raise SystemExit('response mismatch')
            if data in self.received:
                self.duplicate_out += 1
                continue
            self.received.add(data)
            sequence, sent = self.responses[data]
            self.rtt.append(now-sent)
            self.gap = max(self.gap, t-self.last)
            self.last = t
            # A late or superseded return cannot renew the input lease.
            if sequence > self.fresh_id and now-sent < .330:
                self.fresh_gap = max(self.fresh_gap, t-self.fresh_last)
                self.fresh_last, self.fresh_id = t, sequence

    def report(self, name):
        # Drain late returns for loss/RTT only. Deliberate silence at the end
        # of the test must not count as an inter-packet stall.
        delays = sorted(self.rtt)
        def percentile(p):
            return round(1000*delays[math.ceil(len(delays)*p/100)-1]) if delays else 0
        print(f'BURST {name} sent={len(self.requests)} skipped={self.skipped}'
              f' mac={len(self.arrived)} replies={len(self.responses)} received={len(delays)}'
              f' dup_in={self.duplicate_in} dup_out={self.duplicate_out}'
              f' p50_ms={percentile(50)} p95_ms={percentile(95)} p99_ms={percentile(99)}'
              f' max_ms={percentile(100)} slow330={sum(d>=.330 for d in delays)}'
              f' mac_gap_ms={round(1000*max(self.mac_gap,self.stop-self.mac_last))}'
              f' gap_ms={round(1000*max(self.gap,self.stop-self.last))}'
              f' fresh_gap_ms={round(1000*max(self.fresh_gap,self.stop-self.fresh_last))}', flush=True)


def burst(sockets, clients, *, loaded=False):
    # Let the two shell pipes start before the first pair of markers.
    time.sleep(.25)
    start = due = time.monotonic()
    stop = start + DURATION
    lanes = [Lane(sockets[i], clients[i], i == 1, start, loaded=loaded) for i in range(2)]
    inputs = [fd for lane in lanes for fd in (lane.sock, lane.client.stdout)]
    while True:
        now = time.monotonic()
        if now >= stop+DRAIN:
            break
        if due <= now < stop:
            for lane in lanes:
                lane.send()
            # Keep USB writes on each pipe at least 25 ms apart, even after
            # a scheduler stall. Never flush missed samples back-to-back.
            due = max(due+INTERVAL, time.monotonic()+.025)
        wake = due if now < stop and due < stop else stop+DRAIN
        ready = select.select(inputs, [], [], max(0, wake-time.monotonic()))[0]
        for lane in lanes:
            if lane.sock in ready:
                lane.echo()
            if lane.client.stdout in ready:
                lane.receive()
    for name, lane in zip(('control','video'), lanes):
        lane.report(name)
    if any(lane.buffer for lane in lanes):
        raise SystemExit('incomplete Pad burst response')
    if any(not lane.rtt for lane in lanes):
        raise SystemExit('missing burst returns')
