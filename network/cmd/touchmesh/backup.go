package main

import (
	"sync"
	"time"

	mesh "touchlab.local/network"
)

const (
	backupAfter       = 135 * time.Millisecond
	backupSpacing     = 25 * time.Millisecond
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

// A slow echo keeps UDP live, but its RTT still warrants a control copy.
// Stop copying when the primary path falls back to the mesh.
func (r *udpRelay) backupDue(now time.Time) bool {
	if r.direct.Load() {
		return false
	}
	r.mu.Lock()
	proof := r.lastProof
	r.mu.Unlock()
	return proof.live(now) && now.Sub(proof.sent) >= backupAfter
}

// Each lane has a dedicated unbuffered handoff and a single writer. A busy
// mesh port drops the optional copy immediately, never blocking primary UDP.
func (r *udpRelay) startBackup(i int, send func([]byte) error) {
	handoff := make(chan smallPacket)
	r.backup[i] = handoff
	r.wg.Go(func() {
		var last time.Time
		for {
			select {
			case <-r.ctx.Done():
				return
			case packet := <-handoff:
				now := time.Now()
				if now.Sub(last) < backupSpacing || !r.backupDue(now) || r.ctx.Err() != nil {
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
	if !backupEligible(ch, len(payload)) || !r.backupDue(time.Now()) {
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
