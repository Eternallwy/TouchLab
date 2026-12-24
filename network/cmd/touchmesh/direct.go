package main

import (
	"context"
	"fmt"
	"time"

	mesh "touchlab.local/network"
)

type pathProber interface {
	Probe(context.Context, mesh.Identity) (mesh.Path, error)
	ProbeVideo(context.Context, mesh.Identity) (mesh.Path, error)
	DirectHint(context.Context, mesh.Identity) bool
	RefreshDiscovery() bool
}

// These are local discovery results, not paths taken by application packets.
// Keep only counters. Never copy the peer, endpoint or error into diagnostics.
type routeStats struct {
	small, large, relayed, failed, upgrades, fallbacks uint64
}

func (s *routeStats) record(large, failed, direct, previous, selected bool) {
	switch {
	case failed:
		s.failed++
	case !direct:
		s.relayed++
	case large:
		s.large++
	default:
		s.small++
	}
	if !previous && selected {
		s.upgrades++
	} else if previous && !selected {
		s.fallbacks++
	}
}

const diagnosticLimit = 999_999_999_999

func (r *udpRelay) routeLine() string {
	r.mu.Lock()
	s := r.routes
	r.mu.Unlock()
	const limit = diagnosticLimit
	return fmt.Sprintf("ROUTE %d %d %d %d %d %d", min(s.small, limit), min(s.large, limit),
		min(s.relayed, limit), min(s.failed, limit), min(s.upgrades, limit), min(s.fallbacks, limit))
}

func p2pLine(s mesh.P2PStats) string {
	const limit = diagnosticLimit
	return fmt.Sprintf("P2P %d %d %d %d %d %d", min(s.Local, limit), min(s.Peer, limit),
		min(s.Sent, limit), min(s.Received, limit), min(s.STUNReplies, limit), s.Mapping)
}

// Discovery returns the first pong. A later direct pong can still update
// tsnet's preferred endpoint, which is trusted for 6.5 s in v1.104.7.
// Recheck within that window even when DERP consistently answers first.
const (
	directRetry     = 150 * time.Millisecond
	directWarmup    = 1500 * time.Millisecond
	directSteady    = 2 * time.Second
	directDiscovery = 4 * time.Second
	secondWarmup    = 900 * time.Millisecond
)

// Only the first successful direct check is a candidate. Require another
// direct response to a video-sized challenge before leaving the UDP relay.
// Once promoted, keep normal checks small and the alternate relay warm.
func (r *udpRelay) checkDirect(ctx context.Context, n pathProber, p mesh.Identity, candidate bool) {
	warmUntil := time.Now().Add(directWarmup)
	// The first endpoints may still be propagating through Headscale when
	// warmup ends. Give both sides one more bounded window on the same socket
	// after the first backoff, without interrupting relay traffic.
	refreshAfter := time.Now().Add(directDiscovery)
	refreshed := false
	retried := false
	for ctx.Err() == nil {
		active := r.direct.Load()
		if !refreshed && !candidate && !active && !time.Now().Before(refreshAfter) {
			refreshed = true
			if n.RefreshDiscovery() {
				warmUntil = time.Now().Add(secondWarmup)
			}
		}
		check, cancel := context.WithTimeout(ctx, 650*time.Millisecond)
		probe := n.Probe
		if candidate {
			probe = n.ProbeVideo
		}
		path, err := probe(check, p)
		failed := err != nil || check.Err() != nil
		cancel()
		if ctx.Err() != nil {
			return
		}
		ok := !failed && path.Direct
		promote := ok && (candidate || active)
		if promote {
			refreshed = true
		}
		r.mu.Lock()
		r.routes.record(candidate, failed, path.Direct, active, promote)
		if promote {
			r.meshResponse = time.Now()
		}
		if active != promote {
			r.controls = controlTraffic{}
			r.repairs.reset()
		}
		r.direct.Store(promote)
		r.mu.Unlock()
		smallRelayed := !candidate && !failed && !path.Direct
		candidate = ok && !promote

		// Keep direct checks off the forwarding path. Coalesce the early
		// wakeups from a silent control lane and bound even repeated retries.
		select {
		case <-ctx.Done():
			return
		case <-time.After(directRetry):
		}
		if candidate || (!promote && (active || time.Now().Before(warmUntil))) {
			continue
		}
		// Let a late UDP reply update tsnet before inspecting CurAddr. One
		// immediate retry can save a full discovery interval. Never promote
		// on the hint, or loop rapidly if DERP keeps winning.
		if smallRelayed && !retried {
			sample, done := context.WithTimeout(ctx, 100*time.Millisecond)
			hint := n.DirectHint(sample, p)
			done()
			if hint {
				retried = true
				continue
			}
		}
		retried = false
		interval := directDiscovery
		if promote {
			interval = directSteady
		}
		select {
		case <-ctx.Done():
			return
		case <-r.recheck:
		case <-time.After(interval - directRetry):
		}
	}
}
