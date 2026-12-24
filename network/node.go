// Package mesh carries TouchLab's already authenticated UDP datagrams over
// embedded tsnet. No TUN device, system routes or desktop permissions are used.
package mesh

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/envknob"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/ipn/store/mem"
	"tailscale.com/logtail"
	"tailscale.com/net/netmon"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

type Identity struct {
	ID tailcfg.StableNodeID
	IP netip.Addr
}

type Node struct {
	server   *tsnet.Server
	stun     bool
	dualSTUN bool
	native6  bool
	self     Identity
	region   tailcfg.DERPRegionID
	directIP netip.Addr
	stop     func()
}

func (n *Node) Identity() Identity { return n.self }
func (n *Node) Close() error {
	if n.stop != nil {
		defer n.stop()
	}
	return n.server.Close()
}

var disableUploads = sync.OnceFunc(func() {
	envknob.SetNoLogsNoSupport()
	logtail.Disable()
})

func labURL(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "http" || u.Hostname() != "127.0.0.1" || u.User != nil || u.Path != "" || u.ForceQuery || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	return err == nil && port > 0 && raw == fmt.Sprintf("http://127.0.0.1:%d", port)
}

// JoinLab accepts only the temporary local Headscale instance. Never leave
// ControlURL or AuthKey empty: tsnet can otherwise use environment defaults.
// The caller owns one private disposable directory per node.
func JoinLab(ctx context.Context, control, dir, name, auth string) (*Node, error) {
	return join(ctx, control, dir, name, auth, Endpoint{Address: netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), 0)}, netip.Addr{})
}

// JoinDevice limits this run to the two LAN addresses in the invitation.
// Control is still loopback-only. A phone uses a dedicated USB reverse port.
func JoinDevice(ctx context.Context, control, dir, name, auth string, mac, pad netip.Addr) (*Node, error) {
	if !mac.Is4() || !mac.IsPrivate() || !pad.Is4() || !pad.IsPrivate() || pad == mac {
		return nil, errors.New("invalid device addresses")
	}
	remote := pad
	if name == "touchlab-pad" {
		remote = mac
	}
	return join(ctx, control, dir, name, auth, Endpoint{Address: netip.AddrPortFrom(mac, 0)}, remote)
}

func meshAddress(st *ipnstate.Status) netip.Addr {
	for _, ip := range st.TailscaleIPs {
		if netip.MustParsePrefix("100.64.0.0/10").Contains(ip) {
			return ip
		}
	}
	return netip.Addr{}
}

func join(ctx context.Context, control, dir, name, auth string, relay Endpoint, directIP netip.Addr) (*Node, error) {
	if !labURL(control) || auth == "" || dir == "" || (name != "touchlab-mac" && name != "touchlab-pad") {
		return nil, errors.New("invalid local Headscale settings")
	}
	disableUploads()
	quiet := func(string, ...any) {}
	server := &tsnet.Server{
		ControlURL: control, Dir: dir, Hostname: name, AuthKey: auth, Ephemeral: true,
		Store: new(mem.Store), UserLogf: quiet, Logf: quiet,
	}
	st, err := server.Up(ctx)
	if err != nil && relay.isTL4Tablet(name) && ctx.Err() != context.Canceled {
		if lc, localErr := server.LocalClient(); localErr == nil {
			st, err = relay.resumeStartup(ctx, lc, server.Up)
		}
	}
	if err != nil {
		server.Close()
		if err == ErrTopology || err == ErrRelayPending {
			return nil, err
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		// Do not include a backend response, login URL or auth key in output.
		return nil, errors.New("Headscale registration failed")
	}
	ok := false
	defer func() {
		if !ok {
			server.Close()
		}
	}()
	if st.Self == nil || st.Self.ID == "" {
		return nil, errors.New("missing node identity")
	}
	n := &Node{server: server, directIP: directIP}
	n.self.ID = st.Self.ID
	n.self.IP = meshAddress(st)
	if !n.self.IP.IsValid() {
		return nil, errors.New("missing private mesh IPv4 address")
	}
	lc, err := server.LocalClient()
	if err != nil {
		return nil, err
	}
	dm, err := lc.CurrentDERPMap(ctx)
	if err != nil {
		return nil, errors.New("cannot read local relay map")
	}
	n.region, err = pinnedRegion(dm, relay)
	if err != nil {
		if relay.isTL4Tablet(name) {
			return nil, ErrTopology
		}
		return nil, err
	}
	n.stun = relay.Auto443 && len(dm.Regions[n.region].Nodes) > 1
	n.native6 = relay.Auto443 && relay.ServerName == "udp"
	// pinnedRegion verified one relay and two distinct permitted STUN targets.
	n.dualSTUN = n.native6 && len(dm.Regions[n.region].Nodes) == 3
	ok = true
	return n, nil
}

func labRegion(dm *tailcfg.DERPMap) (tailcfg.DERPRegionID, error) {
	return pinnedRegion(dm, Endpoint{Address: netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), 0)})
}

// Only the temporary Mac controller resolves this one STUN name. Keep
// Android's pure-Go build independent of /etc/resolv.conf. A DNS failure
// or an answer outside the supported Cloudflare ranges omits the node.
func discoveryNode(n *tailcfg.DERPNode, name string) bool {
	if n == nil {
		return false
	}
	ip, err := netip.ParseAddr(n.IPv4)
	if err != nil || !(netip.MustParsePrefix("162.158.0.0/15").Contains(ip) ||
		netip.MustParsePrefix("141.101.64.0/18").Contains(ip)) {
		return false
	}
	return *n == (tailcfg.DERPNode{
		Name: name, RegionID: 999, HostName: "stun.cloudflare.com",
		IPv4: n.IPv4, IPv6: "none", STUNPort: 3478, STUNOnly: true,
	})
}

func pinnedRegion(dm *tailcfg.DERPMap, endpoint Endpoint) (tailcfg.DERPRegionID, error) {
	address := endpoint.Address.Addr()
	bad := errors.New("unexpected DERP topology")
	if dm == nil || len(dm.Regions) != 1 {
		return 0, bad
	}
	for id, region := range dm.Regions {
		if id != 999 || region == nil || region.RegionID != id || len(region.Nodes) == 0 || len(region.Nodes) > 3 {
			return 0, bad
		}
		if endpoint.Auto443 && (!endpoint.Valid() || region.NoMeasureNoHome || region.Avoid) {
			return 0, bad
		}
		// Resolve roles without mutating tsnet's map. Only the self-hosted
		// UDP trial can carry a second, distinct STUN-only IPv4 address.
		var relay, primary, spare *tailcfg.DERPNode
		for _, node := range region.Nodes {
			switch {
			case node == nil:
				return 0, bad
			case !node.STUNOnly && relay == nil:
				relay = node
			case endpoint.Auto443 && primary == nil && discoveryNode(node, "999stun"):
				primary = node
			case endpoint.Auto443 && endpoint.ServerName == "udp" && spare == nil && discoveryNode(node, "999stun2"):
				spare = node
			default:
				return 0, bad
			}
		}
		if spare != nil && (primary == nil || primary.IPv4 == spare.IPv4) {
			return 0, bad
		}
		if relay == nil || relay.RegionID != id || relay.STUNOnly || relay.InsecureForTests || relay.DERPPort <= 0 || relay.DERPPort > 65535 ||
			relay.IPv4 != address.String() || relay.STUNTestIP != "" || relay.CanPort80 {
			return 0, bad
		}
		// Probe selection uses node names. An alias can inadvertently pick
		// the first (STUN-disabled) node twice.
		if endpoint.ServerName != "" && (relay.STUNPort != -1 || relay.Name == "999stun" || relay.Name == "999stun2") {
			return 0, bad
		}
		if address.IsLoopback() {
			if (relay.IPv6 != "" && relay.IPv6 != "none" && relay.IPv6 != "::1") || (relay.HostName != "127.0.0.1" && relay.HostName != "localhost") {
				return 0, bad
			}
		} else if relay.HostName != endpoint.hostname() || relay.IPv6 != "none" || (relay.STUNPort != -1 && !(endpoint.Fingerprint != "" && relay.STUNPort > 0 && relay.STUNPort <= 65535)) {
			return 0, bad
		}
		fingerprint, ok := strings.CutPrefix(relay.CertName, "sha256-raw:")
		hash, err := hex.DecodeString(fingerprint)
		if !ok || err != nil || len(hash) != 32 {
			return 0, errors.New("missing local relay certificate pin")
		}
		if endpoint.Fingerprint != "" && (fingerprint != endpoint.Fingerprint || relay.DERPPort != int(endpoint.Address.Port())) {
			return 0, bad
		}
		return id, nil
	}
	return 0, bad
}

// A non-local public candidate is evidence of address discovery, not a
// successful packet exchange. Never log or return the addresses themselves.
func publicCandidate(endpoints []string, local []netip.Addr) bool {
	for _, endpoint := range endpoints {
		ap, err := netip.ParseAddrPort(endpoint)
		ip := ap.Addr()
		if err == nil && publicEndpoint(ap) && !slices.Contains(local, ip) {
			return true
		}
	}
	return false
}

func (n *Node) Discovery(ctx context.Context) (configured, candidate bool) {
	if !n.stun {
		return false, false
	}
	lc, err := n.server.LocalClient()
	if err != nil {
		return true, false
	}
	s, err := lc.StatusWithoutPeers(ctx)
	if err != nil || s == nil || s.Self == nil || s.Self.ID != n.self.ID {
		return true, false
	}
	local, _, err := netmon.LocalAddresses()
	return true, err == nil && publicCandidate(s.Self.Addrs, local)
}

func matches(peer *ipnstate.PeerStatus, expected Identity) bool {
	return expected.ID != "" && expected.IP.Is4() && peer != nil &&
		peer.ID == expected.ID && slices.Contains(peer.TailscaleIPs, expected.IP)
}

func (n *Node) hasPeer(ctx context.Context, peer Identity) bool {
	if peer.ID == n.self.ID || peer.IP == n.self.IP {
		return false
	}
	lc, err := n.server.LocalClient()
	if err != nil {
		return false
	}
	status, err := lc.Status(ctx)
	if err != nil {
		return false
	}
	for _, p := range status.Peer {
		if matches(p, peer) {
			return true
		}
	}
	return false
}

// Remote pins the sole opposite-role node from the per-session network.
func (n *Node) Remote(ctx context.Context, name string) (Identity, bool) {
	lc, err := n.server.LocalClient()
	if err != nil {
		return Identity{}, false
	}
	st, err := lc.Status(ctx)
	if err != nil || len(st.Peer) != 1 {
		return Identity{}, false
	}
	for _, peer := range st.Peer {
		if peer == nil || peer.ID == "" || peer.ID == n.self.ID || peer.HostName != name {
			continue
		}
		for _, ip := range peer.TailscaleIPs {
			if netip.MustParsePrefix("100.64.0.0/10").Contains(ip) && ip != n.self.IP {
				return Identity{ID: peer.ID, IP: ip}, true
			}
		}
	}
	return Identity{}, false
}

type Path struct {
	Direct bool
	Region tailcfg.DERPRegionID
	RTT    time.Duration
}

// Probe only an explicitly selected node. Merely having a home DERP or a
// populated peer list is not evidence that a packet used that path.
func (n *Node) Probe(ctx context.Context, peer Identity) (Path, error) {
	return n.probe(ctx, peer, 0)
}

// ProbeVideo tests the outgoing leg with a padded disco packet before
// moving video off a working relay. Match the inner IPv4/UDP datagram plus
// WireGuard transport header and tag. The response is still a small pong.
func (n *Node) ProbeVideo(ctx context.Context, peer Identity) (Path, error) {
	return n.probe(ctx, peer, MaxPacket+20+8+32)
}

func (n *Node) probe(ctx context.Context, peer Identity, size int) (Path, error) {
	if !n.hasPeer(ctx, peer) {
		return Path{}, errors.New("mesh peer not confirmed")
	}
	lc, err := n.server.LocalClient()
	if err != nil {
		return Path{}, err
	}
	r, err := lc.PingWithOpts(ctx, peer.IP, tailcfg.PingDisco, local.PingOpts{Size: size})
	if err != nil || r == nil || r.Err != "" || r.IsLocalIP || r.PeerRelay != "" {
		return Path{}, errors.New("no confirmed peer response")
	}
	p := Path{RTT: time.Duration(r.LatencySeconds * float64(time.Second)), Region: r.DERPRegionID}
	switch {
	case r.Endpoint != "" && r.DERPRegionID == 0:
		ap, err := netip.ParseAddrPort(r.Endpoint)
		if err != nil || ap.Port() == 0 || (n.directIP.IsValid() && ap.Addr() != n.directIP) || (!n.directIP.IsValid() && n.stop == nil && !onThisHost(ap.Addr())) || (n.stop != nil && !n.validTransport(ap.Addr())) {
			return Path{}, errors.New("unexpected direct address in local test")
		}
		p.Direct = true
	case r.Endpoint == "" && r.DERPRegionID == n.region:
	default:
		return Path{}, errors.New("unrecognized mesh path")
	}
	return p, nil
}

func onThisHost(ip netip.Addr) bool {
	if ip.IsLoopback() {
		return true
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return false
	}
	for _, addr := range addrs {
		if a, err := netip.ParsePrefix(addr.String()); err == nil && a.Addr().Unmap() == ip.Unmap() {
			return true
		}
	}
	return false
}
