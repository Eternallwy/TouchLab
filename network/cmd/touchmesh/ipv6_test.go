package main

import (
	"net"
	"net/netip"
	"testing"
)

func TestIPv6MustShareSelectedInterface(t *testing.T) {
	v4 := netip.MustParseAddr("192.168.7.12")
	v6 := netip.MustParseAddr("2606:4700:1234::123")
	ip := func(addr netip.Addr) net.Addr { return &net.IPNet{IP: addr.AsSlice()} }
	addrs := []net.Addr{ip(netip.MustParseAddr("fe80::1")), ip(v6), ip(v4)}
	if macIPv6(addrs, v4) != v6 || macIPv6(addrs, v4.Next()).IsValid() || macIPv6(addrs[:1], v4).IsValid() {
		t.Fatal("Mac must advertise only the selected interface")
	}
	hint := v4.String() + "," + v6.String()
	if androidIPv6(hint, v4) != v6 || androidIPv6(hint, v4.Next()).IsValid() {
		t.Fatal("Android candidate must match the current IPv4 route")
	}
	for _, bad := range []string{"", v6.String(), v4.String() + ",fe80::1", hint + "%wlan0", hint + ",other", hint + "\n"} {
		if androidIPv6(bad, v4).IsValid() {
			t.Fatal("invalid Android candidate accepted")
		}
	}
}
