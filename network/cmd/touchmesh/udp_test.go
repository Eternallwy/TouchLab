package main

import (
	"bytes"
	"context"
	"fmt"
	"net"
	"net/netip"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"

	mesh "touchlab.local/network"
)

func TestUDPReceiveWindow(t *testing.T) {
	key := relayKey("test-pad", strings.Repeat("ab", 32))
	packet := func(kind byte, seq uint64, size int) []byte {
		return relayPacket(key, mesh.Host, kind, seq, make([]byte, size))
	}
	var w receivedWindow
	const jump = 4096
	badTag := packet(controlKind, jump, 68)
	badTag[len(badTag)-1] ^= 1
	badPayload := packet(videoKind, jump, 1188)
	badPayload[headerSize] ^= 1
	for name, p := range map[string][]byte{
		"short":        []byte("TLU1"),
		"tag":          badTag,
		"payload":      badPayload,
		"zero":         packet(controlKind, 0, 68),
		"wrong role":   relayPacket(key, mesh.Tablet, controlKind, jump, make([]byte, 68)),
		"wrong key":    relayPacket([]byte("other"), mesh.Host, controlKind, jump, make([]byte, 68)),
		"unknown kind": packet(9, jump, 68),
		"control":      packet(controlKind, jump, 88),
		"video":        packet(videoKind, jump, 1189),
		"probe":        packet(probeKind, jump, 17),
		"echo":         packet(echoKind, jump, 15),
	} {
		if kind, data := w.open(p, key, mesh.Host); kind != 0 || data != nil || w.high != 0 {
			t.Fatalf("%s accepted or advanced sequence", name)
		}
	}

	// Control, video and probes share one counter, including out-of-order arrivals.
	for _, c := range []struct {
		kind byte
		seq  uint64
		size int
		ok   bool
	}{
		{videoKind, 3, 1188, true},
		{controlKind, 1, 68, true},
		{probeKind, 2, 16, true},
		{controlKind, 3, 68, false},
		{probeKind, 2, 16, false},
		{echoKind, 1028, 16, true},
		{videoKind, 4, 68, false},
		{videoKind, 5, 68, true},
		{echoKind, 1028, 16, false},
	} {
		kind, data := w.open(packet(c.kind, c.seq, c.size), key, mesh.Host)
		if c.ok && (kind != c.kind || len(data) != c.size) || !c.ok && (kind != 0 || data != nil) {
			t.Fatalf("unexpected receive result for %+v", c)
		}
	}
}

func TestUDPControlFreshness(t *testing.T) {
	listen := func() *net.UDPConn {
		c, err := net.ListenUDP("udp4", net.UDPAddrFromAddrPort(netip.AddrPortFrom(localhost, 0)))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	sender, app := listen(), listen()
	pad := &udpRelay{role: mesh.Tablet, conn: listen(), key: []byte("local-test")}
	pad.ctx, pad.cancel = context.WithCancel(t.Context())
	defer pad.close()
	lanes := [2]lane{{sock: listen(), seen: &pathWindow{}}}
	lanes[0].bind(app.LocalAddr().(*net.UDPAddr).AddrPort().Port())
	pad.wg.Go(func() { pad.listen(pad.ctx, &lanes) })

	send := func(seq uint64, duplicate bool) {
		t.Helper()
		data := bytes.Repeat([]byte{byte(seq)}, 68)
		if duplicate {
			lanes[0].seen.duplicate(data, false, time.Now()) // mesh won this race
		}
		packet := relayPacket(pad.key, mesh.Host, controlKind, seq, data)
		if _, err := sender.WriteToUDP(packet, pad.conn.LocalAddr().(*net.UDPAddr)); err != nil {
			t.Fatal(err)
		}
		if !duplicate {
			app.SetReadDeadline(time.Now().Add(time.Second))
			var buf [69]byte
			if n, err := app.Read(buf[:]); err != nil || !bytes.Equal(data, buf[:n]) {
				t.Fatalf("unexpected application delivery at %d", seq)
			}
		}
	}
	// The relay reader is serial. Each lower-numbered envelope also acts
	// as a barrier ensuring the preceding delivery has finished.
	send(10, false)
	send(9, false)
	pad.mu.Lock()
	pad.lastProof = udpProof{sent: time.Now(), received: time.Now()}
	pad.mu.Unlock()
	pad.sentControl(time.Now())
	waiting := func() bool {
		pad.mu.Lock()
		defer pad.mu.Unlock()
		return !pad.controls.waiting.IsZero()
	}
	send(8, false)
	send(11, true)
	send(7, false)
	if !waiting() {
		t.Fatal("old or duplicated control cleared the outstanding request")
	}
	send(12, false)
	send(6, false)
	if waiting() {
		t.Fatal("fresh primary control did not end protection")
	}
}

func TestUDPProofDeadline(t *testing.T) {
	r := &udpRelay{ready: make(chan struct{})}
	start := time.Now()
	at := func(ms int) time.Time { return start.Add(time.Duration(ms) * time.Millisecond) }
	token, stale, older := [16]byte{1}, [16]byte{2}, [16]byte{3}
	r.probes[0] = challenge{token, start}
	r.probes[1] = challenge{stale, at(-250)}
	r.probes[2] = challenge{older, at(-10)}
	r.confirm(token[:], at(-1))
	r.confirm(make([]byte, 16), at(1))
	r.confirm(stale[:], at(50))
	if r.healthy(at(50)) || r.backupDue(mesh.Control, at(50)) || r.lastProof != (udpProof{}) {
		t.Fatal("invalid, premature or stale echo enabled UDP")
	}
	r.confirm(token[:], at(250))
	r.confirm(older[:], at(270))
	r.confirm(token[:], at(280))
	if !r.probes[0].sent.IsZero() || !r.probes[2].sent.IsZero() {
		t.Fatal("matched challenges must be consumed")
	}
	for _, ms := range []int{250, 300, 549, 550, 600} {
		if want := ms < 550; r.healthy(at(ms)) != want || r.backupDue(mesh.Control, at(ms)) != want {
			t.Fatalf("expected UDP and backup=%v after %dms", want, ms)
		}
	}
}

func TestUDPSlowEchoAndOutage(t *testing.T) {
	// 250 ms RTT leaves only 50 ms until a send-based deadline, less
	// than the 85 ms probe interval. Even one missed echo must be safe.
	r := &udpRelay{ready: make(chan struct{})}
	start := time.Now()
	var last time.Time
	for i := range 125 {
		sent := start.Add(time.Duration(i) * checkEvery)
		token := [16]byte{byte(i + 1)}
		r.probes[i%len(r.probes)] = challenge{token, sent}
		received := sent.Add(250 * time.Millisecond)
		if i == 57 {
			continue // One dropped echo.
		}
		before := received.Add(-time.Nanosecond)
		if i > 0 && (!r.healthy(before) || !r.backupDue(mesh.Control, before)) {
			t.Fatalf("route flapped before echo %d", i)
		}
		r.confirm(token[:], received)
		if !r.healthy(received) || !r.backupDue(mesh.Control, received) {
			t.Fatalf("slow route must keep control backup at echo %d", i)
		}
		last = received
	}

	at := func(ms int) time.Time { return last.Add(time.Duration(ms) * time.Millisecond) }
	token := [16]byte{201}
	r.probes[0] = challenge{token, last}
	r.confirm(token[:], at(300))
	if !r.healthy(at(299)) || r.healthy(at(300)) || r.backupDue(mesh.Control, at(300)) {
		t.Fatal("the 300 ms echo cannot revive an expired route")
	}
	fresh := [16]byte{202}
	r.probes[1] = challenge{fresh, at(340)}
	r.confirm(fresh[:], at(380))
	if !r.healthy(at(380)) || r.backupDue(mesh.Control, at(474)) || !r.backupDue(mesh.Control, at(475)) {
		t.Fatal("fast recovery must reset the backup threshold to the new send time")
	}
}

// Use the same key derivation, datagram server and shutdown signal as the
// temporary relay, without opening a public listener or starting a mesh node.
func pythonRelay(t *testing.T) (mesh.Endpoint, func()) {
	t.Helper()
	const script = `
import asyncio, socket, sys
from tunnel import relay_keys
from relay_listener import HEADER, TAG, Relay, serve_datagrams

class LossyRelay(Relay):
    def forward(self, packet, address, now, repairs=None):
        delivery = super().forward(packet, address, now, repairs)
        # Lose one marked test video after caching, on the way to the Pad.
        if delivery and packet[4:6] == b'\x01\x02' and packet[HEADER.size:-TAG] == bytes([22])*1188:
            return None
        return delivery

async def main():
    keys = relay_keys("test-auth-host-1", "test-auth-pad-02", "ab"*32)
    relay = LossyRelay(*(bytes.fromhex(k) for k in keys.decode("ascii").split()))
    loop = asyncio.get_running_loop()
    done = asyncio.Event()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", 0))
        sock.setblocking(False)
        loop.add_reader(sock, serve_datagrams, loop, sock, relay)
        loop.add_reader(sys.stdin.fileno(), done.set)
        print(sock.getsockname()[1], flush=True)
        await asyncio.wait_for(done.wait(), 6)
        loop.remove_reader(sock)
        loop.remove_reader(sys.stdin.fileno())

asyncio.run(main())
`
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, "python3", "-B", "-u", "-c", script)
	cmd.Dir = "../../../tools/mesh"
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	stop := sync.OnceFunc(func() {
		stdin.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("relay exited: %v %s", err, stderr.String())
		}
	})
	t.Cleanup(stop)
	var p uint16
	if _, err := fmt.Fscanln(stdout, &p); err != nil || p == 0 {
		t.Fatalf("no UDP loopback port: %v", err)
	}
	return mesh.Endpoint{Address: netip.AddrPortFrom(localhost, p), Fingerprint: strings.Repeat("ab", 32), ServerName: "udp", Auto443: true}, stop
}

func TestUDPRelayLoopback(t *testing.T) {
	ep, stop := pythonRelay(t)
	listen := func() *net.UDPConn {
		s, err := net.ListenUDP("udp4", net.UDPAddrFromAddrPort(netip.AddrPortFrom(localhost, 0)))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { s.Close() })
		return s
	}
	type client struct {
		relay *udpRelay
		lanes [2]lane
		app   [2]*net.UDPConn
	}
	connect := func(role mesh.Role, auth string) *client {
		c := new(client)
		for i := range c.lanes {
			c.lanes[i].sock, c.app[i] = listen(), listen()
			if !c.lanes[i].bind(c.app[i].LocalAddr().(*net.UDPAddr).AddrPort().Port()) {
				t.Fatal("failed to bind local lane")
			}
		}
		c.relay = openRelay(t.Context(), invite{role: role, key: auth, endpoint: ep}, &c.lanes)
		t.Cleanup(c.relay.close)
		return c
	}
	host, pad := connect(mesh.Host, "test-auth-host-1"), connect(mesh.Tablet, "test-auth-pad-02")
	for _, c := range []*client{host, pad} {
		select {
		case <-c.relay.ready:
		case <-time.After(2 * time.Second):
			t.Fatalf("no UDP proof for role %d", c.relay.role)
		}
		if c.relay.fast() != 1 {
			t.Fatal("UDP relay not selected")
		}
	}

	host.relay.direct.Store(true)
	if host.relay.fast() != 1 || host.relay.forward(mesh.Control, make([]byte, 68)) {
		t.Fatal("direct route must preempt healthy UDP relay")
	}
	host.relay.direct.Store(false)
	for i, tc := range []struct {
		src, dst *client
		ch       mesh.Channel
		size     int
	}{
		{host, pad, mesh.Control, 68},
		{pad, host, mesh.Control, 68},
		{pad, host, mesh.Control, 88},
		{host, pad, mesh.Video, 1188},
		{pad, host, mesh.Video, 68},
	} {
		want := bytes.Repeat([]byte{byte(i + 1)}, tc.size)
		before := tc.dst.relay.received.Load()
		if !tc.src.relay.forward(tc.ch, want) {
			t.Fatalf("send %d failed", i)
		}
		idx := tc.ch - mesh.Control
		sock := tc.dst.app[idx]
		if err := sock.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
			t.Fatal(err)
		}
		var buf [mesh.MaxPacket + 1]byte
		n, from, err := sock.ReadFromUDPAddrPort(buf[:])
		if err != nil || from != tc.dst.lanes[idx].sock.LocalAddr().(*net.UDPAddr).AddrPort() || !bytes.Equal(buf[:n], want) {
			t.Fatalf("local delivery %d: n=%d from=%v err=%v", i, n, from, err)
		}
		if tc.dst.relay.received.Load()-before != uint64(headerSize+tc.size+tagSize) {
			t.Fatalf("wrong byte count for packet %d", i)
		}
	}
	// No Mac retry. Only an authenticated kind 5 request and the relay's
	// signed cache can recover marker 22. Each marker must arrive once.
	pending := map[byte]bool{21: true, 22: true, 23: true}
	for _, marker := range []byte{21, 22, 23} {
		if !host.relay.forward(mesh.Video, bytes.Repeat([]byte{marker}, mesh.MaxPacket)) {
			t.Fatal("failed to send repair fixture")
		}
	}
	pad.app[1].SetReadDeadline(time.Now().Add(time.Second))
	for len(pending) > 0 {
		var payload [mesh.MaxPacket + 1]byte
		n, err := pad.app[1].Read(payload[:])
		if err != nil || n != mesh.MaxPacket || !pending[payload[0]] ||
			!bytes.Equal(payload[:n], bytes.Repeat([]byte{payload[0]}, n)) {
			t.Fatalf("repair did not deliver the original test video exactly once; pending=%v", pending)
		}
		delete(pending, payload[0])
	}
	// A silent mesh should trigger a bounded recheck and an immediate
	// alternate path for small messages without duplicating video.
	host.relay.direct.Store(true)
	host.relay.mu.Lock()
	host.relay.meshResponse = time.Now().Add(-backupAfter)
	host.relay.mu.Unlock()
	ctrl := bytes.Repeat([]byte{6}, 68)
	if host.relay.forward(mesh.Video, make([]byte, mesh.MaxPacket)) || len(host.relay.recheck) != 0 ||
		!host.relay.forward(mesh.Control, ctrl) || len(host.relay.recheck) != 1 {
		t.Fatal("silent mesh protection did not stay selective")
	}
	if err := pad.app[0].SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	var got [mesh.MaxPacket]byte
	if n, err := pad.app[0].Read(got[:]); err != nil || !bytes.Equal(ctrl, got[:n]) {
		t.Fatal("control packet did not reach the tablet over the warm relay")
	}
	host.relay.receivedControl(false, true)
	if host.relay.forward(mesh.Control, ctrl) {
		t.Fatal("normal direct traffic should resume after a mesh response")
	}
	host.relay.direct.Store(false)
	stop()
	time.Sleep(320 * time.Millisecond)
	for _, c := range []*client{host, pad} {
		if c.relay.fast() != 0 || c.relay.forward(mesh.Control, make([]byte, 68)) || c.relay.forward(mesh.Video, make([]byte, 68)) {
			t.Fatal("both lanes should fall back to mesh after UDP outage")
		}
	}
}

func TestProbeTimingLine(t *testing.T) {
	r := &udpRelay{ready: make(chan struct{})}
	if got := r.statsLine(51, 32); got != "UDPSTATS 51 32 0" {
		t.Fatal("legacy sample changed", got)
	}
	r.timing = &probeTiming{}
	t0 := time.Now().Add(-3 * time.Second)
	r.timing.wrote(t0, 500*time.Microsecond, true)
	if got := r.statsLine(51, 32); got != "UDPSTATS 51 32 0 1 0 0 0 0 0" {
		t.Fatal("first probe must have no gap", got)
	}
	r.timing.wrote(t0.Add(85*time.Millisecond), 11*time.Millisecond, false)
	r.timing.wrote(t0.Add(185*time.Millisecond), time.Millisecond, true)
	r.timing.wrote(t0.Add(270*time.Millisecond), time.Millisecond, true)
	token := [16]byte{1}
	r.probes[0] = challenge{token, t0}
	r.confirm(token[:], t0.Add(10*time.Millisecond))
	proof := r.lastProof
	// A late authenticated echo still indicates when delivery resumed.
	r.probes[1] = challenge{token, t0.Add(85 * time.Millisecond)}
	r.confirm(token[:], t0.Add(723*time.Millisecond))
	if r.lastProof != proof || r.healthy(t0.Add(723*time.Millisecond)) {
		t.Fatal("late echo extended route")
	}
	if got := r.statsLine(51, 32); got != "UDPSTATS 51 32 0 3 100 11 1 2 713" {
		t.Fatal("wrong session maxima", got)
	}
}

func TestProbeTimingCountsFailedProbeOnly(t *testing.T) {
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	r := &udpRelay{conn: c, timing: &probeTiming{}}
	for _, kind := range []byte{probeKind, echoKind, controlKind, videoKind} {
		if r.send(kind, make([]byte, 16)) {
			t.Fatal("closed socket reported success")
		}
	}
	if r.timing.failures != 1 || r.timing.sent != 0 {
		t.Fatal("non-probe counted")
	}
}
