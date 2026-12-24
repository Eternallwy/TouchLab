package mesh

import (
	"net/netip"
	"testing"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/netcheck"
	"tailscale.com/tailcfg"
	"tailscale.com/util/clientmetric"
	"tailscale.com/wgengine/router"
)

func TestScopedNativeIPv6(t *testing.T) {
	ip := netip.MustParseAddr("2606:4700:1234::123")
	auto, legacy := &Node{native6: true}, &Node{}
	if !auto.validTransport(ip) || legacy.validTransport(ip) || ValidEndpointIP(ip) {
		t.Fatal("native transport scope changed control or forced path policy")
	}
	for _, bad := range []string{"::1", "::", "::ffff:1.2.3.4", "fe80::1", "fd00::1",
		"ff02::1", "2001::1", "2001:db8::1", "2002::1", "3fff::1", "2606:4700::1%en0"} {
		addr := netip.MustParseAddr(bad)
		if GlobalIPv6(addr) || auto.validTransport(addr) || publicEndpoint(netip.AddrPortFrom(addr, 40001)) {
			t.Fatal("non-native, reserved or scoped endpoint accepted")
		}
	}
	peer := Identity{ID: "pinned", IP: netip.MustParseAddr("100.64.0.2")}
	ap := netip.AddrPortFrom(ip, 43122)
	peerNode := &tailcfg.Node{StableID: peer.ID, Addresses: []netip.Prefix{netip.PrefixFrom(peer.IP, 32)},
		Endpoints: []netip.AddrPort{ap, ap, netip.MustParseAddrPort("1.2.3.4:43123")}}
	status := &ipnstate.PeerStatus{ID: peer.ID, TailscaleIPs: []netip.Addr{peer.IP}, InMagicSock: true, CurAddr: ap.String()}
	if !auto.directHint(status, peer) || legacy.directHint(status, peer) || peerCandidates(peerNode, peer) != 2 {
		t.Fatal("IPv6 hints and candidate counts must respect path policy")
	}
	if replies, state := mappingSample(&netcheck.Report{GlobalV4Counters: map[netip.AddrPort]int{ap: 2}}); replies != 0 || state != 0 {
		t.Fatal("native IPv6 address counted as IPv4 STUN evidence")
	}
}

func TestNativePortLifecycle(t *testing.T) {
	var ports nativePorts
	ip := netip.MustParseAddr("2606:4700:1234::123")
	bind := func(network string, port uint16) bool {
		return ports.update(router.PortUpdate{UDPPort: port, EndpointNetwork: network})
	}
	if !bind("udp4", 40123) || ports.endpoint(ip).IsValid() {
		t.Fatal("IPv4 port must never be used as a guessed UDP6 listener")
	}
	if bind("udp6", 40124) || !bind("udp4", 40123) || ports.endpoint(ip) != netip.AddrPortFrom(ip, 40124) {
		t.Fatal("lost exact IPv6 bind")
	}
	if ports.endpoint(netip.Addr{}).IsValid() || !bind("udp4", 40123) || ports.endpoint(ip).IsValid() {
		t.Fatal("address removal or failed rebind must withdraw candidate")
	}
	if bind("udp6", 40125) || !bind("udp4", 40125) || ports.endpoint(ip).Port() != 40125 {
		t.Fatal("same-port rebind not recognized")
	}
}

func TestP2PIdentityAndCandidates(t *testing.T) {
	n := new(Node)
	peer := Identity{ID: "pinned", IP: netip.MustParseAddr("100.64.0.2")}
	ap := netip.MustParseAddrPort("1.2.3.4:10000")
	node := &tailcfg.Node{
		StableID: peer.ID, Addresses: []netip.Prefix{netip.PrefixFrom(peer.IP, 32)},
		Endpoints: []netip.AddrPort{ap, ap, netip.MustParseAddrPort("1.2.3.4:10001"),
			netip.MustParseAddrPort("10.1.2.3:54321"), netip.MustParseAddrPort("100.64.0.2:54321"),
			netip.MustParseAddrPort("1.2.3.4:0"), {}},
	}
	status := &ipnstate.PeerStatus{ID: peer.ID, TailscaleIPs: []netip.Addr{peer.IP}, InMagicSock: true, CurAddr: ap.String()}
	if peerCandidates(node, peer) != 2 || !n.directHint(status, peer) {
		t.Fatal("missing verified candidates or path hint")
	}
	for _, other := range []Identity{{ID: "different", IP: peer.IP}, {ID: peer.ID, IP: peer.IP.Next()}, {}} {
		if peerCandidates(node, other) != 0 || n.directHint(status, other) {
			t.Fatal("accepted mismatched peer")
		}
	}
	for _, change := range []func(*ipnstate.PeerStatus){
		func(p *ipnstate.PeerStatus) { p.CurAddr = "" },
		func(p *ipnstate.PeerStatus) { p.CurAddr = "127.0.0.1:9999" },
		func(p *ipnstate.PeerStatus) { p.PeerRelay = "relay" },
		func(p *ipnstate.PeerStatus) { p.InMagicSock = false },
	} {
		p := *status
		change(&p)
		if n.directHint(&p, peer) {
			t.Fatal("accepted unconfirmed path hint")
		}
	}
}

func TestMappingObservations(t *testing.T) {
	for _, name := range []string{"magicsock_disco_sent_udp", "magicsock_disco_recv_udp"} {
		if !clientmetric.HasPublished(name) {
			t.Fatal("pinned library missing required counter")
		}
	}
	a := netip.MustParseAddrPort("1.2.3.4:10000")
	b := netip.MustParseAddrPort("1.2.3.4:10001")
	for _, tc := range []struct {
		report           *netcheck.Report
		replies, mapping uint64
	}{
		{nil, 0, 0},
		{&netcheck.Report{}, 0, 0},
		{&netcheck.Report{GlobalV4Counters: map[netip.AddrPort]int{a: 1}}, 1, 0},
		{&netcheck.Report{GlobalV4Counters: map[netip.AddrPort]int{a: 2}}, 2, 1},
		{&netcheck.Report{GlobalV4Counters: map[netip.AddrPort]int{a: 1, b: 1}}, 2, 2},
	} {
		if n, state := mappingSample(tc.report); n != tc.replies || state != tc.mapping {
			t.Fatalf("unexpected mapping observation %d/%d", n, state)
		}
	}
}
