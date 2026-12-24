package main

import (
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	mesh "touchlab.local/network"
)

type lane struct {
	target atomic.Uint32
	sock   *net.UDPConn
	wire   *mesh.Port
	seen   *pathWindow
}

var localhost = netip.MustParseAddr("127.0.0.1")

func (l *lane) bind(p uint16) bool {
	if p == 0 {
		return false
	}
	return l.target.CompareAndSwap(0, uint32(p)) || l.target.Load() == uint32(p)
}

func (l *lane) send(role mesh.Role, ch mesh.Channel, relay *udpRelay) {
	buf := make([]byte, mesh.MaxPacket+1)
	for {
		size, from, err := l.sock.ReadFromUDPAddrPort(buf)
		if err != nil {
			return
		}
		if from.Addr() != localhost || !ch.Allows(role, size) {
			continue
		}
		if role == mesh.Tablet && !l.bind(from.Port()) {
			continue
		}
		if uint32(from.Port()) != l.target.Load() {
			continue
		}
		if relay != nil && relay.forward(ch, buf[:size]) {
			continue
		}
		if l.wire.Send(buf[:size]) != nil {
			return
		}
	}
}

func (l *lane) deliver(ch mesh.Channel, relay *udpRelay) {
	buf := make([]byte, mesh.MaxPacket+1)
	for {
		size, err := l.wire.Receive(buf)
		if err != nil {
			return
		}
		delivered, err := l.localDelivery(buf[:size], false)
		if err != nil {
			return
		}
		if ch == mesh.Control && relay != nil {
			relay.receivedControl(false, delivered)
		}
	}
}

func (l *lane) localDelivery(payload []byte, udp bool) (bool, error) {
	port := l.target.Load()
	if port == 0 || l.seen.duplicate(payload, udp, time.Now()) {
		return false, nil
	}
	_, err := l.sock.WriteToUDPAddrPort(payload, netip.AddrPortFrom(localhost, uint16(port)))
	return err == nil, err
}
