package main

import (
	"net"
	"net/netip"
	"os"
	"runtime"
	"strings"

	mesh "touchlab.local/network"
)

func routed(remote netip.Addr) (netip.Addr, error) {
	c, err := net.DialUDP("udp4", nil, net.UDPAddrFromAddrPort(netip.AddrPortFrom(remote, 41781)))
	if err != nil {
		return netip.Addr{}, err
	}
	defer c.Close()
	return c.LocalAddr().(*net.UDPAddr).AddrPort().Addr().Unmap(), nil
}

func androidIPv6(hint string, selected netip.Addr) netip.Addr {
	v4, v6, found := strings.Cut(hint, ",")
	ip, err := netip.ParseAddr(v6)
	if !found || err != nil || !selected.Is4() || v4 != selected.String() || !mesh.GlobalIPv6(ip) {
		return netip.Addr{}
	}
	return ip
}

func macIPv6(addrs []net.Addr, selected netip.Addr) netip.Addr {
	var candidate netip.Addr
	matched := false
	for _, raw := range addrs {
		addr, ok := raw.(*net.IPNet)
		if !ok {
			continue
		}
		ip, _ := netip.AddrFromSlice(addr.IP)
		matched = matched || ip.Unmap() == selected
		if !candidate.IsValid() && mesh.GlobalIPv6(ip) {
			candidate = ip
		}
	}
	if !matched {
		return netip.Addr{}
	}
	return candidate
}

func nativeCandidate(remote netip.Addr) func() netip.Addr {
	hint := os.Getenv("TOUCHLAB_LOCAL_IPV6")
	os.Unsetenv("TOUCHLAB_LOCAL_IPV6")
	return func() netip.Addr {
		selected, err := routed(remote)
		if err != nil || !selected.Is4() || selected.IsLoopback() {
			return netip.Addr{}
		}
		if runtime.GOOS == "android" {
			// Android restricts interface enumeration. The app selects one
			// global address on the same physical interface. Verify that
			// it still belongs to this device without sending any packet.
			ip := androidIPv6(hint, selected)
			if ip.IsValid() {
				c, err := net.DialUDP("udp6", &net.UDPAddr{IP: ip.AsSlice()},
					net.UDPAddrFromAddrPort(netip.AddrPortFrom(ip, 41781)))
				if err == nil {
					c.Close()
					return ip
				}
			}
		} else if runtime.GOOS == "darwin" {
			interfaces, _ := net.Interfaces()
			for _, iface := range interfaces {
				if !strings.HasPrefix(iface.Name, "en") || iface.Flags&net.FlagUp == 0 ||
					iface.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
					continue
				}
				addrs, _ := iface.Addrs()
				if ip := macIPv6(addrs, selected); ip.IsValid() {
					return ip
				}
			}
		}
		return netip.Addr{}
	}
}
