package mesh

import (
	"context"
	"net/netip"
	"slices"
	"time"

	"tailscale.com/types/views"
	"tailscale.com/util/eventbus"
	"tailscale.com/wgengine/router"
)

// GlobalIPv6 permits native unscoped global unicast candidates only. The
// pinned control/relay endpoint, mesh identity and application stay IPv4.
func GlobalIPv6(ip netip.Addr) bool {
	if ip.Zone() != "" || !netip.MustParsePrefix("2000::/3").Contains(ip) {
		return false
	}
	for _, reserved := range []string{"2001::/23", "2001:db8::/32", "2002::/16", "3fff::/20"} {
		if netip.MustParsePrefix(reserved).Contains(ip) {
			return false
		}
	}
	return true
}

func (n *Node) validTransport(ip netip.Addr) bool {
	return ValidEndpointIP(ip) || n.native6 && GlobalIPv6(ip)
}

// magicsock v1.104.7 binds udp6 before udp4. A successful bind publishes
// the actual port for that family. A lone udp4 event means udp6 failed.
type nativePorts struct {
	pending, current uint16
}

func (p *nativePorts) update(ev router.PortUpdate) bool {
	switch ev.EndpointNetwork {
	case "udp6":
		p.pending = ev.UDPPort
	case "udp4":
		p.current, p.pending = p.pending, 0
		return true
	}
	return false
}

func (p nativePorts) endpoint(ip netip.Addr) netip.AddrPort {
	if p.current == 0 || !GlobalIPv6(ip) {
		return netip.AddrPort{}
	}
	return netip.AddrPortFrom(ip, p.current)
}

// AdvertiseCandidates owns the whole static endpoint list. The two native
// UDP sockets can have different ephemeral ports, so never mix families.
func (n *Node) AdvertiseCandidates(lookup func() netip.Addr) func() {
	if !n.native6 {
		return func() {}
	}
	useIPv6 := GlobalIPv6(lookup())
	if !useIPv6 && !n.dualSTUN {
		return func() {}
	}
	sys := n.server.Sys()
	ms := sys.MagicSock.Get()
	client := sys.Bus.Get().Client("touchlab-native-udp")
	sub := eventbus.Subscribe[router.PortUpdate](client)
	done := make(chan struct{})
	go func() {
		defer close(done)
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		var ports nativePorts
		var v6 netip.AddrPort
		var nextLookup time.Time
		var previous []netip.AddrPort
		alternate := alternateMapping{bound: time.Now()}
		for {
			select {
			case <-sub.Done():
				return
			case ev := <-sub.Events():
				if !ports.update(ev) {
					continue
				}
				// Never carry evidence across socket rebinds, even on port reuse.
				alternate = alternateMapping{bound: time.Now()}
				nextLookup = time.Time{}
			case <-tick.C:
			}
			now := time.Now()
			if useIPv6 && !now.Before(nextLookup) {
				v6 = ports.endpoint(lookup())
				nextLookup = now.Add(10 * time.Second)
			}
			var endpoints []netip.AddrPort
			if v6.IsValid() {
				endpoints = append(endpoints, v6)
			}
			if n.dualSTUN {
				if ap := alternate.observe(ms.GetLastNetcheckReport(context.Background()), now); ap.IsValid() {
					endpoints = append(endpoints, ap)
				}
			}
			if !slices.Equal(endpoints, previous) {
				ms.SetStaticEndpoints(views.SliceOf(endpoints))
				previous = endpoints
			}
		}
	}()
	// Subscribe after registration, then ask tsnet to rebind its existing
	// sockets with keepCurrentPort. Do not open another listener or port map.
	// SetStaticEndpoints also refreshes STUN on each candidate change.
	if useIPv6 {
		ms.Rebind()
	}
	return func() { client.Close(); <-done }
}
