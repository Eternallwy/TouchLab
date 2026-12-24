package mesh

import (
	"context"
	"net/netip"
	"slices"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/netcheck"
	"tailscale.com/tailcfg"
	"tailscale.com/util/clientmetric"
)

// RefreshDiscovery asks the existing tsnet UDP socket to refresh its
// advertised endpoints. The host may have waited minutes for enrollment.
// Never substitute the port of TouchLab's separate connected relay socket.
func (n *Node) RefreshDiscovery() {
	if n.stun {
		n.server.Sys().MagicSock.Get().ReSTUN("touchlab-peer-synchronized")
	}
}

// A DERP pong can win the CLI ping while a later authenticated UDP pong
// changes tsnet's preferred path. This is only a hint to probe again.
func (n *Node) DirectHint(ctx context.Context, peer Identity) bool {
	lc, err := n.server.LocalClient()
	if err != nil {
		return false
	}
	st, err := lc.Status(ctx)
	if err != nil || st == nil || len(st.Peer) != 1 {
		return false
	}
	for _, p := range st.Peer {
		return n.directHint(p, peer)
	}
	return false
}

func (n *Node) directHint(p *ipnstate.PeerStatus, peer Identity) bool {
	if !matches(p, peer) || !p.InMagicSock || p.PeerRelay != "" {
		return false
	}
	ap, err := netip.ParseAddrPort(p.CurAddr)
	return err == nil && ap.Port() != 0 && n.validTransport(ap.Addr())
}

// P2PStats is a numeric snapshot. Only Sent and Received are cumulative.
// These are discovery messages, never evidence of delivered application data.
type P2PStats struct {
	Local, Peer, Sent, Received, STUNReplies, Mapping uint64
}

func publicEndpoint(ap netip.AddrPort) bool {
	return ap.Port() != 0 && (ValidEndpointIP(ap.Addr()) && !ap.Addr().IsPrivate() || GlobalIPv6(ap.Addr()))
}

func candidateCount(endpoints []netip.AddrPort) uint64 {
	unique := make(map[netip.AddrPort]struct{})
	for _, ap := range endpoints {
		if publicEndpoint(ap) {
			unique[ap] = struct{}{}
		}
	}
	return uint64(len(unique))
}

func peerCandidates(node *tailcfg.Node, peer Identity) uint64 {
	if node == nil || peer.ID == "" || node.StableID != peer.ID || !peer.IP.Is4() ||
		!slices.Contains(node.Addresses, netip.PrefixFrom(peer.IP, 32)) {
		return 0
	}
	return candidateCount(node.Endpoints)
}

// The same STUN target can answer multiple retries. Report what was
// observed on this socket during one netcheck, never infer a NAT type.
func mappingSample(report *netcheck.Report) (replies, mapping uint64) {
	if report == nil {
		return 0, 0
	}
	distinct := 0
	for ap, count := range report.GlobalV4Counters {
		if ap.Addr().Is4() && publicEndpoint(ap) && count > 0 {
			replies += uint64(count)
			distinct++
		}
	}
	if replies > 1 {
		mapping = 1
		if distinct > 1 {
			mapping = 2
		}
	}
	return
}

func (n *Node) P2P(ctx context.Context, peer Identity) P2PStats {
	var s P2PStats
	// touchmesh runs one node per process. The pinned version increments
	// sent after a successful write and recv after authentication and parse.
	for _, metric := range clientmetric.Metrics() {
		switch metric.Name() {
		case "magicsock_disco_sent_udp":
			s.Sent = uint64(max(0, metric.Value()))
		case "magicsock_disco_recv_udp":
			s.Received = uint64(max(0, metric.Value()))
		}
	}
	if n.stun {
		s.STUNReplies, s.Mapping = mappingSample(n.server.Sys().MagicSock.Get().GetLastNetcheckReport(ctx))
	}
	lc, err := n.server.LocalClient()
	if err != nil {
		return s
	}
	if st, err := lc.StatusWithoutPeers(ctx); err == nil && st != nil && matches(st.Self, n.self) {
		var addrs []netip.AddrPort
		for _, raw := range st.Self.Addrs {
			if ap, err := netip.ParseAddrPort(raw); err == nil {
				addrs = append(addrs, ap)
			}
		}
		s.Local = candidateCount(addrs)
	}
	// PeerStatus.Addrs is populated for self only. Read the control-plane
	// node from the in-process LocalAPI, without retaining any endpoints.
	if info, err := lc.WhoIs(ctx, peer.IP.String()); err == nil && info != nil {
		s.Peer = peerCandidates(info.Node, peer)
	}
	return s
}
