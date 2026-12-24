package main

import (
	"context"
	"encoding/binary"
	"time"
)

const (
	repairGrace   = 4 * time.Millisecond
	repairExpiry  = 40 * time.Millisecond
	repairSpacing = 16 * time.Millisecond
	repairBatch   = 8
)

// The tablet cannot tell which missing host sequences contained video.
// Only the relay can answer, from its short-lived signed video cache.
// Keep a bounded, ordered list of missing numbers, never the payloads.
// All fields except wake are protected by udpRelay.mu.
type repairQueue struct {
	wake chan struct{}
	high uint64
	last time.Time
	n    int
	gaps [2 * repairBatch]struct {
		seq uint64
		at  time.Time
	}

	lastRequest time.Time
	spent       [64]time.Time // one slot per fragment in a rolling second
	next        int
}

func (q *repairQueue) reset() {
	if q != nil {
		// Rate limits outlive route changes and discontinuities.
		q.high, q.n = 0, 0
	}
}

func (q *repairQueue) remove(i int) {
	copy(q.gaps[i:], q.gaps[i+1:q.n])
	q.n--
}

func (q *repairQueue) observe(seq, high uint64, now time.Time) {
	if seq < high {
		// Reordering or a repair. Neither establishes a new baseline.
		for i := range q.n {
			if q.gaps[i].seq == seq {
				q.remove(i)
				break
			}
		}
		return
	}
	if q.high == 0 || now.Sub(q.last) >= checkEvery || seq-q.high > uint64(len(q.gaps))+1 {
		q.n = 0
	} else {
		for missing := q.high + 1; missing < seq && q.n < len(q.gaps); missing++ {
			q.gaps[q.n].seq, q.gaps[q.n].at = missing, now
			q.n++
			if q.n == 1 {
				select {
				case q.wake <- struct{}{}:
				default:
				}
			}
		}
	}
	q.high, q.last = seq, now
}

// take returns a ready request, the delay until the next eligible gap, or
// zeroes for an empty queue. Consume before sending: a loss or an old relay
// that ignores kind 5 must never produce a retry loop.
func (q *repairQueue) take(now time.Time) (base, mask uint64, wait time.Duration) {
	for q.n > 0 && now.Sub(q.gaps[0].at) >= repairExpiry {
		q.remove(0)
	}
	if q.n == 0 {
		return
	}
	wait = max(repairGrace-now.Sub(q.gaps[0].at), repairSpacing-now.Sub(q.lastRequest))
	if wait > 0 {
		return
	}
	base = q.gaps[0].seq
	for count := 0; count < repairBatch && q.n > 0; count++ {
		if now.Sub(q.spent[q.next]) < time.Second {
			q.n = 0
			break
		}
		gap := q.gaps[0]
		if gap.seq-base >= 64 || now.Sub(gap.at) < repairGrace {
			break
		}
		mask |= 1 << (gap.seq - base)
		q.spent[q.next] = now
		q.next = (q.next + 1) % len(q.spent)
		q.remove(0)
	}
	if mask == 0 {
		return 0, 0, 0
	}
	q.lastRequest = now
	return base, mask, 0
}

func (r *udpRelay) observeHost(seq, high uint64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	if r.direct.Load() || !r.lastProof.live(now) {
		r.repairs.reset()
		return
	}
	r.repairs.observe(seq, high, now)
}

// A single optional writer waits for gaps, not for retransmissions. Never
// delay the reader, hold the relay lock over I/O or send requests via mesh.
func (r *udpRelay) repairLoop(ctx context.Context) {
	for ctx.Err() == nil {
		r.mu.Lock()
		now := time.Now()
		if r.direct.Load() || !r.lastProof.live(now) {
			r.repairs.reset()
		}
		base, mask, wait := r.repairs.take(now)
		r.mu.Unlock()
		if mask != 0 {
			var request [16]byte
			binary.BigEndian.PutUint64(request[:8], base)
			binary.BigEndian.PutUint64(request[8:], mask)
			r.send(repairKind, request[:])
			continue
		}
		if wait > 0 {
			select {
			case <-ctx.Done():
				return
			case <-time.After(wait):
			}
		} else {
			select {
			case <-ctx.Done():
				return
			case <-r.repairs.wake:
			}
		}
	}
}
