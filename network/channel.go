package mesh

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"time"
)

type Role uint8

const (
	Host Role = iota + 1
	Tablet
)

type Channel uint16

const (
	Control   Channel = 41781
	Video     Channel = 41782
	MaxPacket         = 68 + 1120 // TLV1 header, nonce, authentication tag and video fragment
)

// The application still authenticates every packet and owns pairing,
// approval, subscription, sharing and input mode. No packet is decrypted here.
func (ch Channel) Allows(sender Role, size int) bool {
	switch ch {
	case Control:
		return sender == Tablet && (size == 68 || size == 88) || sender == Host && size == 68
	case Video:
		return sender == Tablet && size == 68 || sender == Host && size >= 68 && size <= MaxPacket
	}
	return false
}

type Port struct {
	conn    net.PacketConn
	channel Channel
	role    Role
	peer    netip.AddrPort
}

func (n *Node) Open(ctx context.Context, role Role, ch Channel, peer Identity) (*Port, error) {
	if !ch.Allows(role, 68) || !n.hasPeer(ctx, peer) {
		return nil, errors.New("unexpected service or peer")
	}
	local := netip.AddrPortFrom(n.self.IP, uint16(ch))
	conn, err := n.server.ListenPacket("udp4", local.String())
	if err != nil {
		return nil, err
	}
	return &Port{conn: conn, channel: ch, role: role, peer: netip.AddrPortFrom(peer.IP, uint16(ch))}, nil
}

func (p *Port) Send(data []byte) error {
	if !p.channel.Allows(p.role, len(data)) {
		return errors.New("unexpected outgoing packet size")
	}
	_, err := p.conn.WriteTo(data, net.UDPAddrFromAddrPort(p.peer))
	return err
}

// One spare byte prevents a truncated oversized packet from passing as valid.
func (p *Port) Receive(buf []byte) (int, error) {
	if len(buf) < MaxPacket+1 {
		return 0, errors.New("receive buffer too small")
	}
	sender := Tablet
	if p.role == Tablet {
		sender = Host
	}
	for {
		size, src, err := p.conn.ReadFrom(buf)
		if err != nil {
			return 0, err
		}
		addr, ok := src.(*net.UDPAddr)
		if ok && addr.AddrPort() == p.peer && p.channel.Allows(sender, size) {
			return size, nil
		}
	}
}

func (p *Port) Close() error                      { return p.conn.Close() }
func (p *Port) SetReadDeadline(t time.Time) error { return p.conn.SetReadDeadline(t) }

// Synchronize uses TCP on the mesh-only control port after both UDP sockets
// are bound. Peer discovery and even a successful path ping can finish on
// one side several seconds before the other is able to receive datagrams.
func (n *Node) Synchronize(ctx context.Context, role Role, peer Identity) error {
	conn, err := n.synchronize(ctx, role, peer, false)
	if err == nil {
		conn.Close()
	}
	return err
}

// OpenSession retains the verified TCP socket instead of creating an extra
// remotely accessible listener. Its lifetime is independent of the setup
// timeout. Callers must close it on cancellation or on any framing error.
func (n *Node) OpenSession(ctx context.Context, role Role, peer Identity) (*Session, error) {
	conn, err := n.synchronize(ctx, role, peer, true)
	if err != nil {
		return nil, err
	}
	return &Session{conn: conn}, nil
}

func (n *Node) synchronize(ctx context.Context, role Role, peer Identity, session bool) (net.Conn, error) {
	if !n.hasPeer(ctx, peer) {
		return nil, errors.New("unconfirmed sync peer")
	}
	var conn net.Conn
	var err error
	switch role {
	case Host:
		listener, err := n.server.Listen("tcp4", netip.AddrPortFrom(n.self.IP, uint16(Control)).String())
		if err != nil {
			return nil, err
		}
		defer listener.Close()
		stop := context.AfterFunc(ctx, func() { listener.Close() })
		defer stop()
		conn, err = listener.Accept()
		if err != nil {
			return nil, err
		}
	case Tablet:
		for ctx.Err() == nil {
			attempt, cancel := context.WithTimeout(ctx, 4*time.Second)
			conn, err = n.server.Dial(attempt, "tcp4", netip.AddrPortFrom(peer.IP, uint16(Control)).String())
			cancel()
			if err == nil {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
		if conn == nil {
			return nil, ctx.Err()
		}
	default:
		return nil, errors.New("unknown role")
	}
	remote, err := netip.ParseAddrPort(conn.RemoteAddr().String())
	if err != nil || remote.Addr().Unmap() != peer.IP {
		conn.Close()
		return nil, errors.New("unexpected sync peer")
	}
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	err = syncRoles(conn, role, session)
	if !stop() || ctx.Err() != nil || err != nil {
		conn.Close()
		if err == nil {
			err = ctx.Err()
		}
		return nil, err
	}
	return conn, nil
}

func syncRoles(conn net.Conn, role Role, session bool) error {
	// Version the role byte so that a mixed pair fails on both ends before
	// READY. Never fall back to legacy control after a session request.
	var mode byte
	if session {
		mode = 0x80
	}
	if _, err := conn.Write([]byte{mode | byte(role)}); err != nil {
		return err
	}
	var b [1]byte
	if _, err := io.ReadFull(conn, b[:]); err != nil {
		return err
	}
	if b[0] != mode|byte(Host+Tablet-role) {
		return errors.New("sync role mismatch")
	}
	return nil
}
