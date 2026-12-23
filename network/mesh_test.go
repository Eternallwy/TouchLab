package mesh

import (
	"bytes"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

func TestLabIsolation(t *testing.T) {
	if !labURL("http://127.0.0.1:43210") {
		t.Fatal("local temporary controller rejected")
	}
	for _, url := range []string{"", "https://example.com", "http://127.0.0.1:0", "http://127.0.0.1:65536", "http://localhost:8080", "http://127.0.0.1:80@host", "http://user@127.0.0.1:80", "http://127.0.0.1:80/?token=1"} {
		if labURL(url) {
			t.Errorf("invalid lab URL accepted: %q", url)
		}
	}
	node := tailcfg.DERPNode{HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none", RegionID: 999, DERPPort: 45678, CertName: "sha256-raw:" + strings.Repeat("ab", 32)}
	region := &tailcfg.DERPRegion{RegionID: 999}
	dm := &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{999: region}}
	region.Nodes = []*tailcfg.DERPNode{&node}
	if id, err := labRegion(dm); err != nil || id != 999 {
		t.Fatal(err)
	}
	for _, change := range []func(*tailcfg.DERPNode){
		func(d *tailcfg.DERPNode) { d.IPv4 = "192.0.2.1" },
		func(d *tailcfg.DERPNode) { d.IPv6 = "2001:db8::1" },
		func(d *tailcfg.DERPNode) { d.HostName = "example.org" },
		func(d *tailcfg.DERPNode) { d.InsecureForTests = true },
		func(d *tailcfg.DERPNode) { d.CertName = "" },
		func(d *tailcfg.DERPNode) { d.STUNOnly = true },
	} {
		altered := node
		change(&altered)
		region.Nodes[0] = &altered
		if _, err := labRegion(dm); err == nil {
			t.Errorf("invalid relay accepted: %+v", altered)
		}
	}
	region.Nodes[0] = &node
	dm.Regions[1] = &tailcfg.DERPRegion{RegionID: 1}
	if _, err := labRegion(dm); err == nil {
		t.Fatal("additional relay allowed")
	}
}

func TestIdentityAndPacketBounds(t *testing.T) {
	ip := netip.MustParseAddr("100.64.0.2")
	peer := &ipnstate.PeerStatus{ID: "device", TailscaleIPs: []netip.Addr{ip}}
	if !matches(peer, Identity{"device", ip}) || matches(peer, Identity{"replacement", ip}) ||
		matches(peer, Identity{"device", ip.Next()}) || matches(nil, Identity{"device", ip}) {
		t.Fatal("peer must match both address and stable identity")
	}
	for _, size := range []int{-1, 0, 67, 68, 69, 87, 88, 89, 1188, 1189, 65535} {
		if Control.Allows(Host, size) != (size == 68) || Control.Allows(Tablet, size) != (size == 68 || size == 88) ||
			Video.Allows(Host, size) != (size >= 68 && size <= 1188) || Video.Allows(Tablet, size) != (size == 68) ||
			Channel(0).Allows(Host, size) || Video.Allows(Role(0), size) {
			t.Fatalf("bad packet policy: %d", size)
		}
	}
}

func TestPortRejectsUnexpectedTraffic(t *testing.T) {
	udp := func() *net.UDPConn {
		c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	receiver, peer, other := udp(), udp(), udp()
	p := Port{conn: receiver, channel: Video, role: Tablet, peer: peer.LocalAddr().(*net.UDPAddr).AddrPort()}
	if _, err := p.Receive(make([]byte, MaxPacket)); err == nil {
		t.Fatal("truncation guard missing")
	}
	if err := p.Send(make([]byte, 88)); err == nil {
		t.Fatal("invalid feedback")
	}
	send := func(conn *net.UDPConn, n int, b byte) {
		if _, err := conn.WriteToUDP(bytes.Repeat([]byte{b}, n), receiver.LocalAddr().(*net.UDPAddr)); err != nil {
			t.Fatal(err)
		}
	}
	send(other, 68, 1)
	send(peer, 67, 2)
	send(peer, MaxPacket+20, 3)
	send(peer, MaxPacket, 4)
	if err := p.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	var buf [MaxPacket + 1]byte
	if n, err := p.Receive(buf[:]); err != nil || n != MaxPacket || buf[0] != 4 {
		t.Fatalf("n=%d byte=%d err=%v", n, buf[0], err)
	}
}

func TestPathMetrics(t *testing.T) {
	data := `# HELP unrelated
tailscaled_inbound_bytes_total{path="direct_ipv4"} 130
tailscaled_inbound_bytes_total{path="direct_ipv6"} 26
tailscaled_inbound_bytes_total{path="derp"} 4096
tailscaled_outbound_bytes_total{path="derp"} 987
tailscaled_inbound_bytes_total{path="peer_relay_ipv6"} 48`
	b, err := inbound(data)
	if err != nil || b != (Bytes{156, 4096, 48}) {
		t.Fatalf("%+v %v", b, err)
	}
	if _, err := b.Since(Bytes{Direct: 157}); err == nil {
		t.Fatal("counter reset")
	}
	if _, err := inbound("missing"); err == nil {
		t.Fatal("missing metrics")
	}
}
