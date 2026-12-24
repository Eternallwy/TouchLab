package mesh

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

func TestPinnedEndpoint(t *testing.T) {
	server := httptest.NewTLSServer(nil)
	defer server.Close()
	cert := server.Certificate()
	pin := sha256.Sum256(cert.Raw)
	ep := Endpoint{Address: netip.MustParseAddrPort("127.0.0.1:4443"), Fingerprint: hex.EncodeToString(pin[:])}
	state := tls.ConnectionState{PeerCertificates: []*x509.Certificate{cert}}
	if ep.Valid() {
		t.Fatal("loopback cannot be advertised by a device")
	}
	if err := ep.verify(state); err != nil {
		t.Fatalf("pinned IP SAN did not verify: %v", err)
	}
	// The marker must never become a DNS identity, including on a host
	// connecting over loopback rather than the advertised address.
	ipOnly := ep
	ipOnly.ServerName, ipOnly.Auto443 = "ip", true
	if ipOnly.hostname() != "127.0.0.1" || ipOnly.verify(state) != nil {
		t.Fatal("the IP marker must use the address SAN")
	}
	ipOnly.Address = netip.MustParseAddrPort("1.2.3.4:8443")
	ipOnly.OriginPort = ep.Address.Port()
	if !ipOnly.Valid() || ipOnly.verify(state) == nil || !ipOnly.isTL4Tablet("touchlab-pad") {
		t.Fatal("loopback SAN must not authenticate a public TLS endpoint")
	}
	other := ep
	other.Fingerprint = strings.Repeat("a", 64)
	if other.verify(state) == nil || ep.verify(tls.ConnectionState{}) == nil {
		t.Fatal("accepted wrong or absent certificate")
	}
	ep.Address = netip.MustParseAddrPort("192.168.12.7:4443")
	if !ep.Valid() || ep.verify(state) == nil {
		t.Fatal("certificate must cover the advertised address")
	}
	node := &tailcfg.DERPNode{HostName: "192.168.12.7", IPv4: "192.168.12.7", IPv6: "none", RegionID: 999, DERPPort: 4443, STUNPort: -1, CertName: "sha256-raw:" + ep.Fingerprint}
	m := &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{999: {RegionID: 999, Nodes: []*tailcfg.DERPNode{node}}}}
	if _, err := pinnedRegion(m, ep); err != nil {
		t.Fatal(err)
	}
	node.DERPPort++
	if _, err := pinnedRegion(m, ep); err == nil {
		t.Fatal("wrong DERP port allowed")
	}
	node.DERPPort--
	node.CertName = "sha256-raw:" + other.Fingerprint
	if _, err := pinnedRegion(m, ep); err == nil {
		t.Fatal("DERP pin must match control")
	}
}

type localSnapshot struct {
	st *ipnstate.Status
	dm *tailcfg.DERPMap
}

func (s localSnapshot) StatusWithoutPeers(context.Context) (*ipnstate.Status, error) {
	return s.st, nil
}

func (s localSnapshot) CurrentDERPMap(context.Context) (*tailcfg.DERPMap, error) {
	if s.dm == nil {
		return nil, errors.New("raw service response")
	}
	return s.dm, nil
}

func TestTL4StartupScope(t *testing.T) {
	e := Endpoint{Address: netip.MustParseAddrPort("192.168.1.2:443"), Fingerprint: strings.Repeat("a1", 32), ServerName: "example.pinggy.io"}
	if !e.isTL4Tablet("touchlab-pad") || e.isTL4Tablet("touchlab-mac") {
		t.Fatal("TL4 startup retry must be tablet-only")
	}
	for _, change := range []func(*Endpoint){
		func(ep *Endpoint) { ep.ServerName = "" },
		func(ep *Endpoint) { ep.Fingerprint = "" },
		func(ep *Endpoint) { ep.Address = netip.MustParseAddrPort("192.168.1.2:4443") },
	} {
		other := e
		change(&other)
		if other.isTL4Tablet("touchlab-pad") {
			t.Fatal("startup retry must be limited to pinned TL4")
		}
	}
}

func TestEndpointResumeStartup(t *testing.T) {
	e := Endpoint{Address: netip.MustParseAddrPort("192.168.1.2:443"), Fingerprint: strings.Repeat("a1", 32), ServerName: "example.pinggy.io"}
	node := &tailcfg.DERPNode{HostName: e.ServerName, IPv4: e.Address.Addr().String(), IPv6: "none", RegionID: 999, DERPPort: 443, STUNPort: -1, CertName: "sha256-raw:" + e.Fingerprint}
	dm := &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{999: {RegionID: 999, Nodes: []*tailcfg.DERPNode{node}}}}
	valid := func() *ipnstate.Status {
		return &ipnstate.Status{BackendState: "Starting", Self: &ipnstate.PeerStatus{ID: "pad", InNetworkMap: true}, TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.2")}}
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	expired, end := context.WithTimeout(context.Background(), 0)
	defer end()
	noRetry := func(ctx context.Context, snap localSnapshot, want error) {
		t.Helper()
		st, err := e.resumeStartup(ctx, snap, func(context.Context) (*ipnstate.Status, error) { t.Fatal("unexpected retry"); return nil, nil })
		if st != nil || err != want {
			t.Fatalf("got status %v, error %v, want %v", st, err, want)
		}
	}
	snap := localSnapshot{valid(), dm}
	noRetry(expired, snap, ErrRelayPending)
	noRetry(context.Background(), snap, ErrRelayPending)
	noRetry(ctx, localSnapshot{valid(), nil}, ErrControl)
	noRetry(ctx, localSnapshot{nil, dm}, ErrControl)
	for _, change := range []func(*ipnstate.Status){
		func(s *ipnstate.Status) { s.BackendState = "NeedsLogin" },
		func(s *ipnstate.Status) { s.BackendState = "Running" },
		func(s *ipnstate.Status) { s.AuthURL = "login" },
		func(s *ipnstate.Status) { s.Self = nil },
		func(s *ipnstate.Status) { s.Self.InNetworkMap = false },
		func(s *ipnstate.Status) { s.Self.ID = "" },
		func(s *ipnstate.Status) { s.TailscaleIPs = nil },
		func(s *ipnstate.Status) { s.TailscaleIPs[0] = netip.MustParseAddr("192.168.1.1") },
	} {
		st := valid()
		change(st)
		noRetry(ctx, localSnapshot{st, dm}, ErrControl)
	}
	node.DERPPort++
	noRetry(ctx, snap, ErrTopology)
	node.DERPPort--
	for _, fail := range []bool{false, true} {
		calls := 0
		ready := valid()
		ready.BackendState = "Running"
		st, err := e.resumeStartup(ctx, snap, func(c context.Context) (*ipnstate.Status, error) {
			calls++
			if c != ctx || calls != 1 {
				t.Fatal("changed the deadline or retried more than once")
			}
			if fail {
				return nil, errors.New("raw backend error")
			}
			return ready, nil
		})
		if calls != 1 || (fail && (err != ErrRelayPending || st != nil)) || (!fail && (err != nil || st != ready)) {
			t.Fatalf("calls=%d err=%v", calls, err)
		}
	}
	cancel()
	noRetry(ctx, snap, ErrControl)
}

func TestEndpointAddresses(t *testing.T) {
	for _, ip := range []string{"0.0.0.0", "127.0.0.1", "100.64.1.1", "169.254.1.2", "192.0.2.2", "198.18.0.1", "198.51.100.3", "203.0.113.12", "224.0.0.1", "240.0.0.2", "255.255.255.255", "::1"} {
		if ValidEndpointIP(netip.MustParseAddr(ip)) {
			t.Error("accepted", ip)
		}
	}
	for _, ip := range []string{"192.168.1.1", "10.0.0.1", "172.31.2.3", "1.1.1.1"} {
		if !ValidEndpointIP(netip.MustParseAddr(ip)) {
			t.Error("rejected", ip)
		}
	}
}

func TestTL4AutoTopology(t *testing.T) {
	e := Endpoint{Address: netip.MustParseAddrPort("10.1.2.3:443"), Fingerprint: strings.Repeat("ab", 32), ServerName: "trial.pinggy.io", Auto443: true}
	relay := tailcfg.DERPNode{Name: "999a", HostName: e.ServerName, IPv4: e.Address.Addr().String(), IPv6: "none", RegionID: 999, DERPPort: 443, STUNPort: -1, CertName: "sha256-raw:" + e.Fingerprint}
	stun := tailcfg.DERPNode{Name: "999stun", HostName: "stun.cloudflare.com", IPv4: "162.159.207.0", IPv6: "none", RegionID: 999, STUNOnly: true, STUNPort: 3478}
	r := &tailcfg.DERPRegion{RegionID: 999}
	dm := &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{999: r}}
	check := func(ep Endpoint, want bool, nodes ...*tailcfg.DERPNode) {
		t.Helper()
		r.Nodes = nodes
		if id, err := pinnedRegion(dm, ep); (err == nil && id == 999) != want {
			t.Fatalf("wrong map validation outcome, wanted %t", want)
		}
	}
	forced := e
	forced.Auto443 = false
	check(e, true, &relay)
	check(e, true, &relay, &stun)
	check(e, true, &stun, &relay)
	if r.Nodes[0] != &stun || r.Nodes[1] != &relay {
		t.Fatal("validation reordered shared DERP map")
	}
	check(forced, true, &relay)
	check(forced, false, &relay, &stun)
	check(forced, false, &stun, &relay)
	check(e, false, nil)
	check(e, false, &relay, nil)
	check(e, false, nil, &relay)
	check(e, false, &stun, nil)
	check(e, false, nil, &stun)
	check(e, false, &stun)
	check(e, false, &stun, &stun)
	check(e, false, &relay, &relay)
	check(e, false, &relay, &stun, &stun)
	other := e
	other.ServerName = ""
	if other.Valid() {
		t.Fatal("discovery enabled outside TL4")
	}
	check(other, false, &relay, &stun)
	for _, change := range []func(*tailcfg.DERPNode){
		func(n *tailcfg.DERPNode) { n.Name = "duplicate" },
		func(n *tailcfg.DERPNode) { n.HostName += ".invalid" },
		func(n *tailcfg.DERPNode) { n.RegionID = 998 },
		func(n *tailcfg.DERPNode) { n.DERPPort = 443 },
		func(n *tailcfg.DERPNode) { n.STUNPort = 0 },
		func(n *tailcfg.DERPNode) { n.STUNPort = 53 },
		func(n *tailcfg.DERPNode) { n.STUNOnly = false },
		func(n *tailcfg.DERPNode) { n.CertName = relay.CertName },
		func(n *tailcfg.DERPNode) { n.IPv6 = "" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "127.0.0.1" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "162.157.255.255" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "141.101.128.0" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "1.1.1.1" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "::ffff:162.159.207.0" },
		func(n *tailcfg.DERPNode) { n.STUNTestIP = "192.168.1.1" },
		func(n *tailcfg.DERPNode) { n.InsecureForTests = true },
		func(n *tailcfg.DERPNode) { n.CanPort80 = true },
	} {
		n := stun
		change(&n)
		check(e, false, &relay, &n)
		check(e, false, &n, &relay)
	}
	for _, change := range []func(*tailcfg.DERPNode){
		func(n *tailcfg.DERPNode) { n.Name = stun.Name },
		func(n *tailcfg.DERPNode) { n.STUNPort = 3478 },
		func(n *tailcfg.DERPNode) { n.STUNTestIP = "127.0.0.1" },
		func(n *tailcfg.DERPNode) { n.DERPPort++ },
		func(n *tailcfg.DERPNode) { n.CertName = "sha256-raw:" + strings.Repeat("cd", 32) },
		func(n *tailcfg.DERPNode) { n.HostName = "other.pinggy.io" },
	} {
		n := relay
		change(&n)
		check(e, false, &n, &stun)
		check(e, false, &stun, &n)
	}
	stun.IPv4 = "141.101.127.255"
	check(e, true, &relay, &stun)
	e.Address = netip.MustParseAddrPort("1.2.3.4:8443")
	e.ServerName = "ip"
	relay.HostName, relay.IPv4, relay.DERPPort = "1.2.3.4", "1.2.3.4", 8443
	check(e, true, &relay)
	check(e, true, &relay, &stun)
	check(e, true, &stun, &relay)
	spare := stun
	spare.Name, spare.IPv4 = "999stun2", "162.159.207.1"
	check(e, false, &relay, &stun, &spare)
	udp := e
	udp.ServerName = "udp"
	check(udp, true, &relay, &stun, &spare)
	check(udp, true, &spare, &relay, &stun)
	check(udp, false, &relay, &spare)
	check(udp, false, &relay, &stun, &spare, &spare)
	for _, change := range []func(*tailcfg.DERPNode){
		func(n *tailcfg.DERPNode) { n.IPv4 = stun.IPv4 },
		func(n *tailcfg.DERPNode) { n.IPv4 = "1.2.3.4" },
		func(n *tailcfg.DERPNode) { n.HostName = "other.pinggy.io" },
		func(n *tailcfg.DERPNode) { n.Name = stun.Name },
		func(n *tailcfg.DERPNode) { n.DERPPort = 8443 },
		func(n *tailcfg.DERPNode) { n.STUNPort = 443 },
		func(n *tailcfg.DERPNode) { n.STUNOnly = false },
	} {
		n := spare
		change(&n)
		check(udp, false, &relay, &stun, &n)
		check(udp, false, &n, &relay, &stun)
	}
	for _, change := range []func(*tailcfg.DERPNode){
		func(n *tailcfg.DERPNode) { n.HostName = "ip" },
		func(n *tailcfg.DERPNode) { n.HostName = "trial.pinggy.io" },
		func(n *tailcfg.DERPNode) { n.IPv4 = "1.2.3.5" },
		func(n *tailcfg.DERPNode) { n.STUNPort = 3478 },
		func(n *tailcfg.DERPNode) { n.DERPPort = 443 },
		func(n *tailcfg.DERPNode) { n.CertName = "sha256-raw:" + strings.Repeat("cd", 32) },
	} {
		n := relay
		change(&n)
		check(e, false, &n, &stun)
		check(e, false, &stun, &n)
	}
}

func TestPublicCandidate(t *testing.T) {
	local := []netip.Addr{netip.MustParseAddr("1.2.3.4")}
	other := []string{"", "127.0.0.1:123", "10.1.2.3:654", "100.65.4.3:45", "1.1.1.1:0", "1.2.3.4:500", "198.18.0.1:1"}
	if publicCandidate(other, local) || !publicCandidate(append(other, "1.2.3.5:1234"), local) {
		t.Fatal("misclassified advertised addresses")
	}
}
