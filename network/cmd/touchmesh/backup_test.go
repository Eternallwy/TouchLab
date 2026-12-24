package main

import (
	"bytes"
	"context"
	"errors"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	mesh "touchlab.local/network"
)

func TestSelectiveBackup(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := new(udpRelay)
		r.ctx, r.cancel = context.WithCancel(t.Context())
		defer r.close()
		var sent [2][][]byte
		for i := range sent {
			r.startBackup(i, func(b []byte) error {
				sent[i] = append(sent[i], bytes.Clone(b))
				return errors.New("optional send failed")
			})
		}
		synctest.Wait()
		for _, ch := range r.backup {
			if cap(ch) != 0 {
				t.Fatal("optional sends must not queue")
			}
		}
		ctrl, video := bytes.Repeat([]byte{1}, 88), bytes.Repeat([]byte{2}, 68)
		offer := func(controlCount, videoCount int) {
			t.Helper()
			r.offerBackup(mesh.Control, ctrl)
			r.offerBackup(mesh.Video, video)
			synctest.Wait()
			if len(sent[0]) != controlCount || len(sent[1]) != videoCount {
				t.Fatalf("unexpected counts %d %d", len(sent[0]), len(sent[1]))
			}
		}
		offer(0, 0) // No proof.
		r.lastProof = udpProof{sent: time.Now(), received: time.Now()}
		time.Sleep(135*time.Millisecond - time.Nanosecond)
		offer(0, 0)
		time.Sleep(time.Nanosecond)
		r.direct.Store(true)
		offer(0, 0)
		r.direct.Store(false)
		for _, size := range []int{67, 69, 88, 1188} {
			r.offerBackup(mesh.Video, make([]byte, size))
			synctest.Wait()
		}
		if r.forward(mesh.Control, ctrl) {
			t.Fatal("no primary socket")
		}
		synctest.Wait()
		if len(sent[0])+len(sent[1]) != 0 {
			t.Fatal("copied a fragment or unsuccessful UDP send")
		}
		offer(1, 1)
		time.Sleep(25*time.Millisecond - time.Nanosecond)
		offer(1, 1)
		time.Sleep(time.Nanosecond)
		ctrl = ctrl[:68]
		offer(2, 2)
		time.Sleep(140*time.Millisecond - time.Nanosecond)
		offer(3, 3)
		time.Sleep(time.Nanosecond)
		if r.backupDue(mesh.Control, time.Now()) || r.fast() != 0 {
			t.Fatal("300 ms must fall back")
		}
		time.Sleep(25 * time.Millisecond)
		offer(3, 3)
		if len(sent[0][0]) != 88 || !bytes.Equal(sent[0][1], ctrl) || !bytes.Equal(sent[1][0], video) {
			t.Fatal("copy changed length or contents")
		}
	})
}

func TestBackupDoesNotBlockOrRetainBuffers(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := new(udpRelay)
		r.ctx, r.cancel = context.WithCancel(t.Context())
		defer r.close()
		r.lastProof = udpProof{sent: time.Now().Add(-150 * time.Millisecond), received: time.Now()}
		gate := make(chan struct{})
		var writes [][]byte
		r.startBackup(0, func(payload []byte) error {
			<-gate
			writes = append(writes, bytes.Clone(payload))
			return nil
		})
		synctest.Wait()
		data := bytes.Repeat([]byte{4}, 68)
		r.offerBackup(mesh.Control, data)
		data[0]++
		synctest.Wait()
		time.Sleep(50 * time.Millisecond)
		r.offerBackup(mesh.Control, data)
		close(gate)
		synctest.Wait()
		if len(writes) != 1 || writes[0][0] != 4 {
			t.Fatal("buffer mutated or optional copy queued behind blocked write")
		}
	})
}

func TestCrossPathDuplicates(t *testing.T) {
	t0 := time.Now()
	for _, udp := range []bool{false, true} {
		for _, size := range []int{68, 88} {
			var w pathWindow
			p := bytes.Repeat([]byte{1}, size)
			if w.duplicate(p, udp, t0) || w.duplicate(p, udp, t0) {
				t.Fatal("same-path retry lost")
			}
			p[len(p)-1]++
			if w.duplicate(p, !udp, t0) {
				t.Fatal("different payload lost")
			}
			p[len(p)-1]--
			if !w.duplicate(p, !udp, t0) || !w.duplicate(p, !udp, t0) || w.duplicate(p, !udp, t0) {
				t.Fatal("cross-path matches must be pairwise")
			}
			if w.duplicate(p, udp, t0.Add(duplicateLifetime)) {
				t.Fatal("stale record")
			}
			var other pathWindow
			if other.duplicate(p, !udp, t0) {
				t.Fatal("cross-lane match")
			}
		}
	}
	var w pathWindow
	data := make([]byte, 1188)
	if w.duplicate(data, true, t0) || w.duplicate(data, false, t0) {
		t.Fatal("large fragment tracked")
	}
	if w.duplicate(data[:68], true, t0) || w.duplicate(data[:88], false, t0) {
		t.Fatal("length not checked")
	}
	for range len(w.entries) {
		w.duplicate(data[:88], false, t0)
	}
	if w.duplicate(data[:68], false, t0) {
		t.Fatal("ring failed to evict a stale packet")
	}
}

func TestConcurrentArrival(t *testing.T) {
	var w pathWindow
	var group sync.WaitGroup
	var dropped [2]bool
	for i := range 2 {
		group.Go(func() { dropped[i] = w.duplicate(make([]byte, 68), i == 1, time.Now()) })
	}
	group.Wait()
	if dropped[0] == dropped[1] {
		t.Fatal("expected exactly one delivery")
	}
}

func TestDirectControlBackup(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := &udpRelay{lastProof: udpProof{sent: time.Now(), received: time.Now()}}
		r.direct.Store(true)
		r.receivedControl(false, true)
		time.Sleep(backupAfter - time.Nanosecond)
		if r.backupDue(mesh.Control, time.Now()) {
			t.Fatal("healthy direct path should not copy controls")
		}
		time.Sleep(time.Nanosecond)
		r.receivedControl(true, true)
		r.receivedControl(false, false)
		if !r.backupDue(mesh.Control, time.Now()) {
			t.Fatal("silent direct path should protect small messages")
		}
		r.receivedControl(false, true)
		if r.backupDue(mesh.Control, time.Now()) {
			t.Fatal("mesh response should end the backup")
		}
		time.Sleep(echoTimeout - backupAfter)
		if r.backupDue(mesh.Control, time.Now()) {
			t.Fatal("backup must not use expired UDP proof")
		}
	})
}

func TestRelayControlSilence(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		pad := &udpRelay{role: mesh.Tablet}
		pad.ctx, pad.cancel = context.WithCancel(t.Context())
		defer pad.close()
		var count [2]int
		for i := range count {
			pad.startBackup(i, func([]byte) error { count[i]++; return nil })
		}
		synctest.Wait()
		send := func(after time.Duration, expected int) {
			t.Helper()
			time.Sleep(after)
			// Successful probe echoes can continue despite a stalled control lane.
			pad.lastProof = udpProof{sent: time.Now(), received: time.Now()}
			pad.sentControl(time.Now())
			pad.offerBackup(mesh.Control, make([]byte, 68))
			pad.offerBackup(mesh.Video, make([]byte, 68))
			synctest.Wait()
			if count != [2]int{expected, 0} {
				t.Fatalf("backup sends %v, want [%d 0]", count, expected)
			}
		}
		send(0, 1)
		send(70*time.Millisecond-time.Nanosecond, 1)
		send(time.Nanosecond, 2)
		send(30*time.Millisecond-time.Nanosecond, 2)
		send(time.Nanosecond, 3)         // quiet control lane accelerates before probe expiry
		pad.receivedControl(false, true) // mesh response
		pad.receivedControl(true, false) // its duplicate over UDP
		send(backupSpacing-time.Nanosecond, 3)
		send(time.Nanosecond, 4)
		pad.receivedControl(true, true) // new primary response
		send(40*time.Millisecond, 4)
		send(controlQuiet, 5) // traffic gap starts a new interval
		send(50*time.Millisecond, 5)
		send(50*time.Millisecond, 6)
		send(75*time.Millisecond, 7)
		send(75*time.Millisecond, 8)
		send(50*time.Millisecond, 8) // accelerated burst expires at 300 ms
	})
}

func TestHealthyRelayControlCopies(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		pad, host := &udpRelay{role: mesh.Tablet}, &udpRelay{role: mesh.Host}
		var requests, replies pathWindow
		var outbound, inbound [][]byte
		for _, r := range []*udpRelay{pad, host} {
			r.ctx, r.cancel = context.WithCancel(t.Context())
			defer r.close()
			r.startBackup(0, func(p []byte) error {
				if r.role == mesh.Tablet {
					outbound = append(outbound, bytes.Clone(p))
				} else {
					inbound = append(inbound, bytes.Clone(p))
				}
				return nil
			})
			r.startBackup(1, func([]byte) error {
				t.Error("healthy control protection copied video")
				return nil
			})
		}
		synctest.Wait()
		for i := range 35 {
			now := time.Now()
			pad.lastProof = udpProof{sent: now, received: now}
			host.lastProof = pad.lastProof
			request := bytes.Repeat([]byte{byte(i)}, 68+20*(i%2))
			reply := bytes.Repeat([]byte{byte(i + 1)}, 68)
			pad.sentControl(now)
			pad.offerBackup(mesh.Control, request)
			pad.offerBackup(mesh.Video, reply)
			synctest.Wait()
			if requests.duplicate(request, true, now) {
				t.Fatal("lost primary request")
			}
			host.receivedControl(true, true)
			if len(outbound) != i/7+1 {
				t.Fatalf("request %d: expected one current copy per 70 ms, got %d", i, len(outbound))
			}
			if i%7 == 0 {
				mirrored := outbound[i/7]
				if !bytes.Equal(request, mirrored) || !requests.duplicate(mirrored, false, now) {
					t.Fatal("request replayed or delivered twice")
				}
				host.receivedControl(false, false)
			}
			host.offerBackup(mesh.Control, reply)
			host.offerBackup(mesh.Video, make([]byte, mesh.MaxPacket))
			synctest.Wait()
			if len(inbound) != len(outbound) {
				t.Fatalf("reply %d: one mirror per request, got %d", i, len(inbound))
			}
			if i%7 == 0 {
				mirrored := inbound[i/7]
				if !bytes.Equal(reply, mirrored) || replies.duplicate(mirrored, false, now) || !replies.duplicate(reply, true, now) {
					t.Fatal("mesh-first reply was changed or delivered twice")
				}
				pad.receivedControl(false, true)
				pad.receivedControl(true, false)
			} else {
				pad.receivedControl(true, true)
			}
			time.Sleep(10 * time.Millisecond)
		}
		time.Sleep(100 * time.Millisecond)
		synctest.Wait()
		if len(outbound) != 5 || len(inbound) != 5 {
			t.Fatal("idle transport replayed a control message")
		}
		pad.direct.Store(true)
		pad.receivedControl(false, true)
		pad.sentControl(time.Now())
		pad.offerBackup(mesh.Control, make([]byte, 68))
		synctest.Wait()
		if len(outbound) != 5 {
			t.Fatal("healthy P2P got an extra control copy")
		}
	})
}

func TestRelayMirrorAfterMeshControl(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		host := &udpRelay{role: mesh.Host, lastProof: udpProof{sent: time.Now(), received: time.Now()}}
		host.ctx, host.cancel = context.WithCancel(t.Context())
		defer host.close()
		copies := 0
		host.startBackup(0, func([]byte) error { copies++; return nil })
		synctest.Wait()
		host.receivedControl(true, true)
		if host.backupDue(mesh.Control, time.Now()) {
			t.Fatal("ordinary UDP request triggered a mirror")
		}
		// The request may get through on UDP, with only the return leg lost.
		// Its authenticated mesh duplicate must protect the next reply.
		host.receivedControl(false, false)
		if !host.backupDue(mesh.Control, time.Now()) || host.backupDue(mesh.Video, time.Now()) {
			t.Fatal("mirror should protect only the control reply")
		}
		host.offerBackup(mesh.Control, make([]byte, 68))
		synctest.Wait()
		if copies != 1 || host.backupDue(mesh.Control, time.Now()) {
			t.Fatal("each request should mirror at most one reply")
		}
		host.receivedControl(false, true)
		time.Sleep(backupAfter)
		host.lastProof = udpProof{sent: time.Now(), received: time.Now()}
		if host.backupDue(mesh.Control, time.Now()) {
			t.Fatal("mirror survived its deadline")
		}
		host.receivedControl(false, true)
		host.lastProof = udpProof{}
		if host.backupDue(mesh.Control, time.Now()) {
			t.Fatal("mirror revived an unproven route")
		}
	})
}
