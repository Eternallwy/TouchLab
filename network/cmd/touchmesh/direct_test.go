package main

import (
	"context"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	mesh "touchlab.local/network"
)

type testProber func(context.Context, mesh.Identity, bool) (mesh.Path, error)

func (f testProber) Probe(ctx context.Context, peer mesh.Identity) (mesh.Path, error) {
	return f(ctx, peer, false)
}

func (f testProber) ProbeVideo(ctx context.Context, peer mesh.Identity) (mesh.Path, error) {
	return f(ctx, peer, true)
}

func (testProber) DirectHint(context.Context, mesh.Identity) bool { return false }
func (testProber) RefreshDiscovery() bool                         { return false }

type latePongProber struct{ testProber }

func (latePongProber) DirectHint(context.Context, mesh.Identity) bool { return true }

type refreshProber struct {
	testProber
	refreshes int
	at        time.Time
}

func (p *refreshProber) RefreshDiscovery() bool {
	p.refreshes++
	p.at = time.Now()
	return true
}

func TestSecondDiscoveryWindow(t *testing.T) {
	for _, reachable := range []bool{false, true} {
		synctest.Test(t, func(t *testing.T) {
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			start := time.Now()
			var p refreshProber
			var small, large int
			p.testProber = func(_ context.Context, _ mesh.Identity, video bool) (mesh.Path, error) {
				// The new endpoint arrives in the middle of the second window.
				if p.refreshes > 0 && time.Since(p.at) < secondWarmup {
					if video {
						large++
					} else {
						small++
					}
				}
				if reachable && p.refreshes > 0 && time.Since(p.at) >= 2*directRetry {
					return mesh.Path{Direct: true}, nil
				}
				return mesh.Path{Region: 999}, nil
			}
			r := new(udpRelay)
			go r.checkDirect(ctx, &p, mesh.Identity{}, false)
			time.Sleep(4 * directDiscovery)
			stop()
			synctest.Wait()
			if p.refreshes != 1 || p.at.Sub(start) < directDiscovery || r.direct.Load() != reachable {
				t.Fatal("failed to bound or use the single rediscovery window")
			}
			if reachable && (small != 3 || large != 1) || !reachable && (small != int(secondWarmup/directRetry) || large != 0) {
				t.Fatalf("unexpected probes in second window: %d small, %d large", small, large)
			}
		})
	}
}

func TestLatePongRechecksWithoutBypassingLargeProbe(t *testing.T) {
	for _, direct := range []bool{false, true} {
		synctest.Test(t, func(t *testing.T) {
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			start := time.Now()
			sizes := make(chan bool, 32)
			prober := latePongProber{func(_ context.Context, _ mesh.Identity, large bool) (mesh.Path, error) {
				if time.Since(start) >= directWarmup {
					sizes <- large
					return mesh.Path{Direct: direct}, nil
				}
				return mesh.Path{Region: 999}, nil
			}}
			r := new(udpRelay)
			go r.checkDirect(ctx, prober, mesh.Identity{}, false)
			time.Sleep(directWarmup)
			synctest.Wait()
			if len(sizes) != 1 || <-sizes || r.direct.Load() {
				t.Fatal("late hint must only trigger a small probe")
			}
			interval := directDiscovery
			if direct {
				interval = directSteady
			}
			time.Sleep(interval - time.Nanosecond)
			stop()
			synctest.Wait()
			if r.direct.Load() != direct || (direct && (len(sizes) != 1 || !<-sizes)) || len(sizes) != 0 {
				t.Fatal("expected one bounded retry then confirmation only on direct")
			}
		})
	}
}

func TestDirectUpgradeAndFallback(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		peer := mesh.Identity{ID: "pinned"}
		ctx, stop := context.WithCancel(t.Context())
		defer stop()
		r := &udpRelay{recheck: make(chan struct{}, 1)}
		type result struct{ large, direct, failed, selected bool }
		results := []result{
			{}, // DERP answered first.
			{direct: true},
			{large: true, direct: true, failed: true}, // unusable at video size
			{direct: true},
			{large: true, direct: true, selected: true},
			{direct: true, selected: true}, // small maintenance ping
			{},                             // a new DERP response invalidates direct
			{direct: true},
			{large: true, direct: true, selected: true},
		}
		var rounds atomic.Int32
		probe := testProber(func(ctx context.Context, p mesh.Identity, large bool) (mesh.Path, error) {
			count := int(rounds.Add(1)) - 1
			if p != peer || count >= len(results) || results[count].large != large {
				t.Errorf("unexpected peer, count or probe size at round %d", count)
				return mesh.Path{}, context.Canceled
			}
			res := results[count]
			if res.failed {
				return mesh.Path{Direct: true}, context.DeadlineExceeded
			}
			return mesh.Path{Direct: res.direct}, nil
		})
		go r.checkDirect(ctx, probe, peer, false)
		for i, res := range results {
			if i > 0 {
				if i == 6 {
					r.recheck <- struct{}{}
				}
				if i == 5 {
					time.Sleep(directSteady - directRetry)
				}
				time.Sleep(directRetry - time.Nanosecond)
				synctest.Wait()
				if int(rounds.Load()) != i {
					t.Fatalf("check %d ran too early", i)
				}
				time.Sleep(time.Nanosecond)
			}
			synctest.Wait()
			if count := int(rounds.Load()); count != i+1 || r.direct.Load() != res.selected {
				t.Fatalf("round %d, count=%d selected=%v", i, count, r.direct.Load())
			}
		}
		stop()
		synctest.Wait()
		if got := r.routeLine(); got != "ROUTE 4 2 2 1 2 1" {
			t.Fatalf("wrong cumulative probe outcomes or switches: %s", got)
		}
	})
}

func TestRouteStatsOptIn(t *testing.T) {
	r := &udpRelay{}
	r.received.Store(13)
	t.Setenv("TOUCHLAB_P2P_STATS", "1")
	samples := 0
	sample := func(relay *udpRelay) string {
		var out strings.Builder
		writeStats(&out, mesh.Bytes{Direct: 5, Relay: 7}, relay, func() mesh.P2PStats {
			samples++
			return mesh.P2PStats{Local: 1, Peer: 2, Sent: 1_000_000_000_000, Received: 3, STUNReplies: 4, Mapping: 2}
		})
		return out.String()
	}
	const pair = "STATS 5 20 0\nUDPSTATS 13 7 0\n"
	for _, value := range []string{"", "true", "0", "01"} {
		t.Setenv("TOUCHLAB_ROUTE_STATS", value)
		if got := sample(r); got != pair {
			t.Fatalf("legacy output changed: %q", got)
		}
	}
	t.Setenv("TOUCHLAB_ROUTE_STATS", "1")
	if got := sample(nil); got != "STATS 5 7 0\n" {
		t.Fatalf("unexpected output without UDP relay: %q", got)
	}
	t.Setenv("TOUCHLAB_P2P_STATS", "01")
	if got := sample(r); got != pair+"ROUTE 0 0 0 0 0 0\n" {
		t.Fatalf("initial route output: %q", got)
	}
	r.timing = new(probeTiming)
	r.routes = routeStats{small: 1_000_000_000_000, large: 2, relayed: 3, failed: 4, upgrades: 5, fallbacks: 6}
	want := "STATS 5 20 0\nUDPSTATS 13 7 0 0 0 0 0 0 0\nROUTE 999999999999 2 3 4 5 6\n"
	if got := sample(r); got != want || sample(r) != want {
		t.Fatalf("unexpected route output: %q", got)
	}
	t.Setenv("TOUCHLAB_P2P_STATS", "1")
	if got := sample(r); got != want+"P2P 1 2 999999999999 3 4 2\n" || samples != 1 {
		t.Fatalf("unexpected P2P output or sampling without opt-in: %q, samples=%d", got, samples)
	}
}

func TestDiscoveryBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, stop := context.WithCancel(t.Context())
		defer stop()
		var times []time.Time
		probe := testProber(func(_ context.Context, _ mesh.Identity, large bool) (mesh.Path, error) {
			if large {
				t.Error("no direct candidate to confirm")
			}
			times = append(times, time.Now())
			return mesh.Path{Region: 999}, nil
		})
		r := new(udpRelay)
		go r.checkDirect(ctx, probe, mesh.Identity{}, false)
		time.Sleep(directWarmup + 3*directDiscovery)
		stop()
		synctest.Wait()
		if len(times) < 4 || len(times) > int(directWarmup/directRetry)+4 {
			t.Fatalf("unbounded or missing discovery: %d", len(times))
		}
		for i := len(times) - 2; i < len(times); i++ {
			if times[i].Sub(times[i-1]) != directDiscovery {
				t.Fatal("steady discovery did not back off")
			}
		}
	})
}
