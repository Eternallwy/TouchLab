package mesh

import (
	"net/netip"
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

// AdvertiseIPv6 runs before peer synchronization. The two native UDP sockets
// can have different ephemeral ports. netmon-derived local endpoints would
// use the IPv4 port for both, so advertise only the socket-confirmed pair.
func (n *Node) AdvertiseIPv6(lookup func() netip.Addr) func() {
	if !n.native6 || !GlobalIPv6(lookup()) {
		return func() {}
	}
	sys := n.server.Sys()
	ms := sys.MagicSock.Get()
	client := sys.Bus.Get().Client("touchlab-native-udp")
	sub := eventbus.Subscribe[router.PortUpdate](client)
	done := make(chan struct{})
	go func() {
		defer close(done)
		tick := time.NewTicker(10 * time.Second)
		defer tick.Stop()
		var ports nativePorts
		var previous netip.AddrPort
		for {
			select {
			case <-sub.Done():
				return
			case ev := <-sub.Events():
				if !ports.update(ev) {
					continue
				}
			case <-tick.C:
			}
			candidate := ports.endpoint(lookup())
			if candidate == previous {
				continue
			}
			var endpoints []netip.AddrPort
			if candidate.IsValid() {
				endpoints = append(endpoints, candidate)
			}
			ms.SetStaticEndpoints(views.SliceOf(endpoints))
			previous = candidate
		}
	}()
	// Subscribe after registration, then ask tsnet to rebind its existing
	// sockets with keepCurrentPort. Do not open another listener or port map.
	// SetStaticEndpoints also refreshes STUN on each candidate change.
	ms.Rebind()
	return func() { client.Close(); <-done }
}
