package main

import (
	"sync"
	"time"

	mesh "touchlab.local/network"
)

const (
	backupAfter       = 135 * time.Millisecond
	backupSpacing     = 25 * time.Millisecond
	controlSpacing    = 70 * time.Millisecond
	controlQuiet      = 100 * time.Millisecond
	duplicateLifetime = time.Second
)

// Copies are of complete sealed messages, not new application requests.
// A value transfer protects the bytes when the local read buffer is reused.
type smallPacket struct {
	size uint8
	data [88]byte
}

func shortPacket(payload []byte) smallPacket {
	p := smallPacket{size: uint8(len(payload))}
	copy(p.data[:], payload)
	return p
}

func backupEligible(ch mesh.Channel, size int) bool {
	return ch == mesh.Control && (size == 68 || size == 88) || ch == mesh.Video && size == 68
}

// Control and probes have independent budgets at the relay. The tablet
// initiates control traffic. Only arm protection while it continues sending.
// Return to the slower cadence after one proof lifetime even when the
// mesh copy wins every race, so the primary can demonstrate recovery.
type controlTraffic struct {
	waiting, lastSend, lastCopy, mirrorUntil time.Time
}

func (r *udpRelay) sentControl(now time.Time) {
	if r.role != mesh.Tablet {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.direct.Load() || !r.lastProof.live(now) {
		return
	}
	c := &r.controls
	if c.waiting.IsZero() || now.Sub(c.lastSend) >= controlQuiet || now.Sub(c.waiting) >= echoTimeout {
		c.waiting = now
	}
	c.lastSend = now
}

// A transport hint cannot renew a probe, an input lease or an app ACK.
// A mesh request at the Mac protects the return leg too, even if the UDP
// copy won the request race. Only the Mac mirrors, preventing feedback.
func (r *udpRelay) receivedControl(udp, delivered bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	if r.direct.Load() {
		if !udp && delivered {
			r.meshResponse = now
		}
		return
	}
	if udp && delivered && r.role == mesh.Tablet {
		// A primary response ends acceleration, but cannot replenish the
		// periodic copy budget on every packet of a fast gesture.
		r.controls.waiting = time.Time{}
	} else if !udp && r.role == mesh.Host && r.lastProof.live(now) {
		r.controls.mirrorUntil = now.Add(backupAfter)
	}
}

// A slow echo keeps UDP live, but its RTT still warrants a copy.
// Stop copying when the primary path falls back to the mesh.
func (r *udpRelay) backupDue(ch mesh.Channel, now time.Time) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.backupDueLocked(ch, now)
}

func (r *udpRelay) backupDueLocked(ch mesh.Channel, now time.Time) bool {
	if !r.lastProof.live(now) {
		return false
	}
	if r.direct.Load() {
		return !r.meshResponse.IsZero() && now.Sub(r.meshResponse) >= backupAfter
	}
	if now.Sub(r.lastProof.sent) >= backupAfter {
		return true
	}
	if ch != mesh.Control {
		return false
	}
	c := &r.controls
	if r.role == mesh.Host {
		return now.Before(c.mirrorUntil)
	}
	// Only the Pad starts periodic protection, using the current packet
	// after a successful UDP write. Nothing is scheduled while idle.
	return r.role == mesh.Tablet && !c.lastSend.IsZero() && now.Sub(c.lastSend) < controlQuiet &&
		(now.Sub(c.lastCopy) >= controlSpacing || !c.waiting.IsZero() && now.Sub(c.waiting) >= controlQuiet)
}

// Recheck the path and spend the budget together. A busy writer never
// consumes a new copy slot. A failed optional write still counts.
func (r *udpRelay) reserveBackup(ch mesh.Channel, now time.Time) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.backupDueLocked(ch, now) {
		return false
	}
	if ch == mesh.Control && !r.direct.Load() {
		r.controls.lastCopy = now
		// One request protects at most one reply, even if UDP got there first.
		r.controls.mirrorUntil = time.Time{}
	}
	return true
}

// Each lane has a dedicated unbuffered handoff and a single writer. A busy
// mesh port drops the optional copy immediately, never blocking primary UDP.
func (r *udpRelay) startBackup(i int, send func([]byte) error) {
	handoff := make(chan smallPacket)
	ch := mesh.Control + mesh.Channel(i)
	r.backup[i] = handoff
	r.wg.Go(func() {
		var last time.Time
		for {
			select {
			case <-r.ctx.Done():
				return
			case packet := <-handoff:
				now := time.Now()
				if now.Sub(last) < backupSpacing || r.ctx.Err() != nil || !r.reserveBackup(ch, now) {
					continue
				}
				last = now
				// Failure does not invalidate the successful primary send.
				_ = send(packet.data[:packet.size])
			}
		}
	})
}

func (r *udpRelay) offerBackup(ch mesh.Channel, payload []byte) {
	if !backupEligible(ch, len(payload)) || !r.backupDue(ch, time.Now()) {
		return
	}
	select {
	case r.backup[ch-mesh.Control] <- shortPacket(payload):
	default:
	}
}

// Independent per-lane rings pair only identical ciphertexts arriving over
// opposite paths. Consume each match once. Repeated sends on the same path
// still reach the application's existing sequence and age validation.
type pathWindow struct {
	mu      sync.Mutex
	next    int
	entries [256]struct {
		at     time.Time
		udp    bool
		packet smallPacket
	}
}

func (w *pathWindow) duplicate(payload []byte, udp bool, now time.Time) bool {
	if w == nil || len(payload) != 68 && len(payload) != 88 {
		return false
	}
	packet := shortPacket(payload)
	w.mu.Lock()
	defer w.mu.Unlock()
	for i := range w.entries {
		e := &w.entries[i]
		if e.udp != udp && !e.at.IsZero() && e.packet == packet && now.Sub(e.at) < duplicateLifetime {
			e.at = time.Time{}
			return true
		}
	}
	entry := &w.entries[w.next]
	entry.packet, entry.udp, entry.at = packet, udp, now
	w.next = (w.next + 1) % len(w.entries)
	return false
}
