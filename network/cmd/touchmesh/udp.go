// The IP-pinned TLS mesh always establishes the session first and remains
// available for direct transport and TCP fallback. UDP only carries the
// application's already sealed datagrams or opaque reachability challenges.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"time"

	mesh "touchlab.local/network"
)

const (
	controlKind byte = iota + 1
	videoKind
	probeKind
	echoKind
	repairKind // tablet to relay only, never accepted from the peer

	headerSize  = 14
	tagSize     = 16
	wireLimit   = headerSize + mesh.MaxPacket + tagSize
	checkEvery  = 85 * time.Millisecond
	maxProbeRTT = 300 * time.Millisecond
	echoTimeout = 300 * time.Millisecond
)

func relayKey(auth, fingerprint string) []byte {
	mac := hmac.New(sha256.New, []byte(auth))
	mac.Write([]byte("touchlab/udp/v1/" + fingerprint))
	return mac.Sum(nil)
}

func signRelay(key, body []byte) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write(body)
	return mac.Sum(nil)[:tagSize]
}

func relayPacket(key []byte, role mesh.Role, kind byte, seq uint64, data []byte) []byte {
	body := make([]byte, headerSize+len(data), headerSize+len(data)+tagSize)
	copy(body, "TLU1")
	body[4] = byte(role)
	body[5] = kind
	binary.BigEndian.PutUint64(body[6:], seq)
	copy(body[headerSize:], data)
	return append(body, signRelay(key, body)...)
}

// Only touched by the single reader. Do not move the window for an
// unauthenticated datagram. Allow video and control to arrive out of order.
type receivedWindow struct {
	high uint64
	seen [1024]uint64
}

func (w *receivedWindow) accept(seq uint64) bool {
	if seq == 0 || (seq <= w.high && w.high-seq >= uint64(len(w.seen))) {
		return false
	}
	slot := &w.seen[seq%uint64(len(w.seen))]
	if *slot == seq {
		return false
	}
	*slot = seq
	if seq > w.high {
		w.high = seq
	}
	return true
}

func (w *receivedWindow) open(packet, key []byte, expected mesh.Role) (byte, []byte) {
	if len(packet) < headerSize+tagSize+16 || len(packet) > wireLimit || string(packet[:4]) != "TLU1" || packet[4] != byte(expected) {
		return 0, nil
	}
	body := packet[:len(packet)-tagSize]
	data := body[headerSize:]
	kind := packet[5]
	switch kind {
	case controlKind:
		if !mesh.Control.Allows(expected, len(data)) {
			return 0, nil
		}
	case videoKind:
		if !mesh.Video.Allows(expected, len(data)) {
			return 0, nil
		}
	case probeKind, echoKind:
		if len(data) != 16 {
			return 0, nil
		}
	default:
		return 0, nil
	}
	if !hmac.Equal(signRelay(key, body), packet[len(body):]) || !w.accept(binary.BigEndian.Uint64(body[6:])) {
		return 0, nil
	}
	return kind, data
}

type challenge struct {
	token [16]byte
	sent  time.Time
}

// The probe send time measures delay and orders echoes. The receive time
// measures silence; a steady stream of slow echoes still proves connectivity.
type udpProof struct {
	sent, received time.Time
}

func (p udpProof) live(now time.Time) bool {
	return !p.received.IsZero() && now.Sub(p.received) < echoTimeout
}

// Probe diagnostics are local, cumulative and independent of path health.
// Only the relay mutex protects these fields. Never hold it over socket IO.
type probeTiming struct {
	lastAttempt, lastEcho       time.Time
	sendGap, writeTime, echoGap time.Duration
	sent, failures, echoes      uint64
}

func (p *probeTiming) wrote(start time.Time, duration time.Duration, ok bool) {
	if !p.lastAttempt.IsZero() {
		p.sendGap = max(p.sendGap, start.Sub(p.lastAttempt))
	}
	p.lastAttempt = start
	p.writeTime = max(p.writeTime, duration)
	if ok {
		p.sent++
	} else {
		p.failures++
	}
}

func (p *probeTiming) echoed(now time.Time) {
	if !p.lastEcho.IsZero() {
		p.echoGap = max(p.echoGap, now.Sub(p.lastEcho))
	}
	p.lastEcho = now
	p.echoes++
}

func (r *udpRelay) statsLine(udp, tcp uint64) string {
	line := fmt.Sprintf("UDPSTATS %d %d %d", udp, tcp, r.fast())
	if r.timing == nil {
		return line
	}
	r.mu.Lock()
	p := *r.timing
	r.mu.Unlock()
	return fmt.Sprintf("%s %d %d %d %d %d %d", line, p.sent, p.sendGap.Milliseconds(),
		p.writeTime.Milliseconds(), p.failures, p.echoes, p.echoGap.Milliseconds())
}

type udpRelay struct {
	conn          *net.UDPConn
	role          mesh.Role
	key           []byte
	received, seq atomic.Uint64
	direct        atomic.Bool
	recheck       chan struct{}
	mu            sync.Mutex
	routes        routeStats
	meshResponse  time.Time
	controls      controlTraffic
	repairs       *repairQueue
	probes        [8]challenge
	next          int
	lastProof     udpProof
	timing        *probeTiming
	ready         chan struct{}
	signaled      sync.Once
	ctx           context.Context
	cancel        context.CancelFunc
	wg            sync.WaitGroup
	backup        [2]chan smallPacket
}

func openRelay(parent context.Context, v invite, lanes *[2]lane) *udpRelay {
	ctx, cancel := context.WithCancel(parent)
	r := &udpRelay{role: v.role, key: relayKey(v.key, v.endpoint.Fingerprint), ctx: ctx, cancel: cancel,
		ready: make(chan struct{}), recheck: make(chan struct{}, 1)}
	// Older app readers require the original four-field UDPSTATS.
	if v.role == mesh.Tablet && os.Getenv("TOUCHLAB_PROBE_STATS") == "1" {
		r.timing = &probeTiming{}
	}
	conn, err := net.DialUDP("udp4", nil, net.UDPAddrFromAddrPort(v.endpoint.Address))
	if err != nil {
		return r
	}
	r.conn = conn
	_ = conn.SetReadBuffer(512 * 1024)
	if r.role == mesh.Tablet {
		r.repairs = &repairQueue{wake: make(chan struct{}, 1)}
		r.wg.Go(func() { r.repairLoop(ctx) })
	}
	for i := range lanes {
		l := &lanes[i]
		l.seen = &pathWindow{}
		if l.wire != nil {
			r.startBackup(i, l.wire.Send)
		}
	}
	r.wg.Go(func() { r.listen(ctx, lanes) })
	r.wg.Go(func() { r.probeLoop(ctx) })
	return r
}
func (r *udpRelay) close() {
	r.cancel()
	if r.conn != nil {
		r.conn.Close()
	}
	r.wg.Wait()
}

func (r *udpRelay) send(kind byte, data []byte) bool {
	if r.conn == nil {
		return false
	}
	packet := relayPacket(r.key, r.role, kind, r.seq.Add(1), data)
	var start time.Time
	if kind == probeKind && r.timing != nil {
		start = time.Now()
	}
	n, err := r.conn.Write(packet)
	ok := err == nil && n == len(packet)
	if !start.IsZero() {
		duration := time.Since(start)
		r.mu.Lock()
		r.timing.wrote(start, duration, ok)
		r.mu.Unlock()
	}
	return ok
}

func (r *udpRelay) probeLoop(ctx context.Context) {
	tick := time.NewTicker(checkEvery)
	defer tick.Stop()
	for ctx.Err() == nil {
		var token [16]byte
		rand.Read(token[:])
		r.mu.Lock()
		r.probes[r.next] = challenge{token, time.Now()}
		r.next = (r.next + 1) % len(r.probes)
		r.mu.Unlock()
		r.send(probeKind, token[:])
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}
func (r *udpRelay) confirm(token []byte, now time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	// Count authenticated, nonduplicate echo arrivals even when too late
	// to renew the route. Route freshness checks below remain unchanged.
	if r.timing != nil {
		r.timing.echoed(now)
	}
	for i := range r.probes {
		p := &r.probes[i]
		age := now.Sub(p.sent)
		if !p.sent.IsZero() && age >= 0 && age < maxProbeRTT && hmac.Equal(token, p.token[:]) {
			sent := p.sent
			*p = challenge{}
			// Out-of-order echoes must not extend the route's lifetime.
			if !sent.After(r.lastProof.sent) || now.Before(r.lastProof.received) {
				return
			}
			if !r.lastProof.live(now) {
				r.controls = controlTraffic{}
				r.repairs.reset()
			}
			r.lastProof = udpProof{sent: sent, received: now}
			r.signaled.Do(func() { close(r.ready) })
			return
		}
	}
}
func (r *udpRelay) healthy(now time.Time) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.lastProof.live(now)
}
func (r *udpRelay) fast() int {
	if r.direct.Load() || r.healthy(time.Now()) {
		return 1
	}
	return 0
}

func (r *udpRelay) forward(ch mesh.Channel, data []byte) bool {
	now := time.Now()
	if r.direct.Load() {
		// Keep video on the selected path while protecting small control
		// messages against a silent mesh. The existing copy worker still
		// offers the same sealed packet on the mesh without queuing it.
		if !backupEligible(ch, len(data)) || !r.backupDue(ch, now) {
			return false
		}
		select {
		case r.recheck <- struct{}{}:
		default:
		}
	} else if !r.healthy(now) {
		return false
	}
	kind := controlKind
	if ch == mesh.Video {
		kind = videoKind
	}
	if !r.send(kind, data) {
		return false
	}
	if ch == mesh.Control {
		r.sentControl(now)
	}
	r.offerBackup(ch, data)
	return true
}

func (r *udpRelay) listen(ctx context.Context, lanes *[2]lane) {
	var window receivedWindow
	var buf [wireLimit + 1]byte
	for ctx.Err() == nil {
		n, err := r.conn.Read(buf[:])
		if err != nil {
			select {
			case <-ctx.Done():
				return
			case <-time.After(35 * time.Millisecond):
			}
			continue
		}
		kind, data := window.open(buf[:n], r.key, mesh.Host+mesh.Tablet-r.role)
		if kind != 0 && r.repairs != nil {
			// Only authenticated, nonduplicate host envelopes reach here.
			// All four kinds consume sequence numbers on the same socket.
			r.observeHost(binary.BigEndian.Uint64(buf[6:]), window.high)
		}
		switch kind {
		case probeKind:
			r.send(echoKind, data)
		case echoKind:
			r.confirm(data, time.Now())
		case controlKind, videoKind:
			r.received.Add(uint64(n))
			// App-level sequence, epoch and age checks still apply. Do not
			// hold a queue or retransmit stale events during path switches.
			delivered, _ := lanes[kind-1].localDelivery(data, true)
			// Deliver reordered packets for app-level validation, but never
			// count an older envelope as fresh primary control activity.
			if kind == controlKind && binary.BigEndian.Uint64(buf[6:]) == window.high {
				r.receivedControl(true, delivered)
			}
		}
	}
}
