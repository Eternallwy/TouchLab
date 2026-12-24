package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"net"
	"testing"
	"testing/synctest"
	"time"

	mesh "touchlab.local/network"
)

func TestRepairReorderingAndMask(t *testing.T) {
	var q repairQueue
	start := time.Now()
	q.observe(100, 100, start)
	q.observe(105, 105, start)
	q.observe(103, 105, start.Add(time.Millisecond))
	q.observe(107, 107, start.Add(time.Millisecond))
	if base, mask, wait := q.take(start.Add(repairGrace - time.Nanosecond)); base != 0 || mask != 0 || wait != time.Nanosecond {
		t.Fatal("missing reorder grace")
	}
	now := start.Add(repairGrace)
	if base, mask, _ := q.take(now); base != 101 || mask != 0b1011 {
		t.Fatalf("want only 101,102,104; got %d %b", base, mask)
	}
	q.observe(102, 107, now)
	if _, mask, wait := q.take(now.Add(time.Millisecond)); mask != 0 || wait != repairSpacing-time.Millisecond {
		t.Fatal("second hole group bypassed request spacing")
	}
	q.observe(106, 107, now.Add(2*time.Millisecond))
	if _, mask, wait := q.take(now.Add(repairSpacing)); mask != 0 || wait != 0 {
		t.Fatal("late original or already requested sequence requested again")
	}

	// Sparse losses can span a full bitmap even with only two missing.
	q.reset()
	now = now.Add(time.Second)
	for i := uint64(1); i <= 66; i++ {
		if i != 2 && i != 65 {
			q.observe(i, i, now)
		}
	}
	if base, mask, _ := q.take(now.Add(repairGrace)); base != 2 || mask != 1<<63|1 {
		t.Fatalf("wrong sparse request: %d %b", base, mask)
	}
}

func TestRepairLimits(t *testing.T) {
	var q repairQueue
	start := time.Now()
	for i := range 9 {
		now := start.Add(time.Duration(i) * repairSpacing)
		q.reset()
		q.observe(1, 1, now)
		q.observe(10, 10, now)
		base, mask, _ := q.take(now.Add(repairGrace))
		if i < 8 && (base != 2 || mask != 255) || i == 8 && (base != 0 || mask != 0) {
			t.Fatalf("request %d exceeded or underused rolling budget: %d %b", i, base, mask)
		}
	}
	now := start.Add(time.Second)
	q.observe(20, 20, now) // idle gap is not a loss
	q.observe(37, 37, now)
	for i := range 2 {
		base, mask, _ := q.take(now.Add(repairGrace + time.Duration(i)*repairSpacing))
		if base != uint64(21+8*i) || mask != 255 {
			t.Fatalf("oversized or incomplete burst: %d %b", base, mask)
		}
	}
	q.observe(39, 39, now)
	q.observe(1000, 1000, now)
	if q.n != 0 {
		t.Fatal("large jump retained prior losses")
	}
	q.observe(1004, 1004, now)
	if _, mask, _ := q.take(now.Add(repairExpiry)); mask != 0 || q.n != 0 {
		t.Fatal("expired loss requested")
	}
}

func TestRepairRequiresLiveRelay(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := &udpRelay{role: mesh.Tablet, repairs: &repairQueue{wake: make(chan struct{}, 1)}}
		r.observeHost(10, 10)
		r.observeHost(12, 12)
		if r.repairs.n != 0 {
			t.Fatal("learned a gap before authentication")
		}
		r.lastProof = udpProof{sent: time.Now(), received: time.Now()}
		r.observeHost(15, 15)
		r.observeHost(18, 18)
		if r.repairs.n != 2 {
			t.Fatal("missing fresh holes")
		}
		r.direct.Store(true)
		r.observeHost(19, 19)
		r.direct.Store(false)
		r.observeHost(16, 19) // stale reordered packet cannot seed the new route
		r.observeHost(25, 25)
		if r.repairs.n != 0 {
			t.Fatal("reused a gap across route changes")
		}
		time.Sleep(echoTimeout - time.Millisecond)
		r.observeHost(27, 27)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		go r.repairLoop(ctx)
		time.Sleep(repairGrace)
		synctest.Wait()
		if r.repairs.n != 0 || r.repairs.next != 0 {
			t.Fatal("sent after proof expired during grace")
		}
	})
}

func TestTabletRepairLoopback(t *testing.T) {
	listen := func() *net.UDPConn {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	server, app := listen(), listen()
	conn, err := net.DialUDP("udp4", nil, server.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	r := &udpRelay{role: mesh.Tablet, conn: conn, key: []byte("local-test"),
		repairs:   &repairQueue{wake: make(chan struct{}, 1)},
		lastProof: udpProof{sent: time.Now(), received: time.Now()}}
	r.ctx, r.cancel = context.WithCancel(t.Context())
	defer r.close()
	lanes := [2]lane{{}, {sock: listen()}}
	lanes[1].bind(app.LocalAddr().(*net.UDPAddr).AddrPort().Port())
	r.wg.Go(func() { r.listen(r.ctx, &lanes) })
	r.wg.Go(func() { r.repairLoop(r.ctx) })
	send := func(kind byte, seq uint64, data []byte, key []byte) {
		t.Helper()
		packet := relayPacket(key, mesh.Host, kind, seq, data)
		if _, err := server.WriteToUDP(packet, conn.LocalAddr().(*net.UDPAddr)); err != nil {
			t.Fatal(err)
		}
	}
	token := make([]byte, 16)
	control := make([]byte, 68)
	send(probeKind, 100, token, r.key)
	send(controlKind, 101, control, r.key)
	send(echoKind, 102, token, r.key)
	send(controlKind, 800, control, []byte("wrong-key"))
	send(repairKind, 103, token, r.key) // never legal inbound
	send(videoKind, 105, bytes.Repeat([]byte{1}, 1188), r.key)
	var request [16]byte
	binary.BigEndian.PutUint64(request[:8], 103)
	binary.BigEndian.PutUint64(request[8:], 3)
	server.SetReadDeadline(time.Now().Add(time.Second))
	for _, want := range [][]byte{
		relayPacket(r.key, mesh.Tablet, echoKind, 1, token),
		relayPacket(r.key, mesh.Tablet, 5, 2, request[:]),
	} {
		var packet [128]byte
		if n, err := server.Read(packet[:]); err != nil || !bytes.Equal(packet[:n], want) {
			t.Fatal("unexpected request, signature or global sequence")
		}
	}
	for _, seq := range []uint64{103, 103, 104} {
		send(videoKind, seq, bytes.Repeat([]byte{byte(seq)}, 1188), r.key)
	}
	app.SetReadDeadline(time.Now().Add(time.Second))
	for _, first := range []byte{1, 103, 104} {
		var packet [1189]byte
		if n, err := app.Read(packet[:]); err != nil || n != 1188 || packet[0] != first {
			t.Fatal("missing, delayed or duplicated delivery after repair")
		}
	}
}
