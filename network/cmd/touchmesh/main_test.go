package main

import (
	"context"
	"net/netip"
	"strings"
	"testing"
	"time"

	mesh "touchlab.local/network"
)

func TestJoinFailure(t *testing.T) {
	for err, want := range map[error]string{
		mesh.ErrTCP: "unreachable", mesh.ErrTLS: "tls", mesh.ErrControl: "control",
		mesh.ErrRelayPending: "relaypending", mesh.ErrTopology: "topology", context.DeadlineExceeded: "registration",
	} {
		if joinFailure(mesh.Tablet, err) != want || joinFailure(mesh.Host, err) != "registration" {
			t.Errorf("unexpected error mapping for %q", want)
		}
	}
}

func TestInvite(t *testing.T) {
	good := "host direct 21112 192.168.0.2 192.168.0.4 abcdefgh12345678"
	for _, line := range []string{good, "pad relay 34000 10.0.0.3 172.16.0.2 abcdefgh12345678"} {
		if _, ok := parse(line); !ok {
			t.Fatal("valid invite rejected")
		}
	}
	for _, pair := range [][2]string{{"host", "root"}, {"direct", "auto"}, {"21112", "0"}, {"21112", "65536"}, {"21112", "01112"}, {"192.168.0.2", "127.0.0.1"}, {"192.168.0.4", "192.168.0.2"}, {"192.168.0.4", "8.8.8.8"}, {"abcdefgh", "a."}, {"abcdefgh", ""}, {"host ", "host  "}} {
		if _, ok := parse(strings.Replace(good, pair[0], pair[1], 1)); ok {
			t.Fatal("bad invite accepted", pair)
		}
	}
}

func TestEndpoint(t *testing.T) {
	var l lane
	if l.bind(0) || !l.bind(2051) || !l.bind(2051) || l.bind(2052) {
		t.Fatal("loopback endpoint pinning")
	}
	if localhost != netip.MustParseAddr("127.0.0.1") {
		t.Fatal("not loopback")
	}
	if _, err := mesh.JoinDevice(context.Background(), "http://127.0.0.1:1234", "ignored", "touchlab-mac", "not-used", localhost, netip.MustParseAddr("192.168.1.4")); err == nil {
		t.Fatal("loopback device accepted")
	}
	if ch := mesh.Video; ch.Allows(mesh.Tablet, mesh.MaxPacket) || !ch.Allows(mesh.Host, mesh.MaxPacket) {
		t.Fatal("invalid video packet")
	}
	if port("1234") != 1234 || port("bad") != 0 {
		t.Fatal("invalid endpoint")
	}
}

func TestTL3(t *testing.T) {
	pin := strings.Repeat("ad", 32)
	for _, mode := range []string{"wan-direct", "wan-relay", "wan-auto"} {
		line := "pad " + mode + " 12345 10.1.2.3 " + pin + " abcdefgh12345678"
		v, ok := parse(line)
		if !ok || !v.endpoint.Valid() || v.role != mesh.Tablet || v.auto != (mode == "wan-auto") || v.direct != (mode == "wan-direct") {
			t.Error("wrong path", mode)
		}
		for _, wrong := range []string{pin[:60], strings.ToUpper(pin), "192.168.1.1", strings.Repeat("zz", 32)} {
			if _, ok := parse(strings.Replace(line, pin, wrong, 1)); ok {
				t.Error("bad TLS fingerprint accepted")
			}
		}
	}
}

func TestTL4(t *testing.T) {
	good := "pad wan-relay 443 10.0.0.10 " + strings.Repeat("a1", 32) + " abcdefgh12345678 trial-1.x.pinggy-free.link"
	v, ok := parse(good)
	if !ok || v.endpoint.ServerName != "trial-1.x.pinggy-free.link" || v.direct || v.auto {
		t.Fatal("valid 443 invitation rejected")
	}
	for _, role := range []string{"host", "pad"} {
		for _, mode := range []string{"wan-relay", "wan-auto"} {
			line := strings.NewReplacer("pad", role, "wan-relay", mode).Replace(good)
			v, ok := parse(line)
			if !ok || v.auto != (mode == "wan-auto") || v.endpoint.Auto443 != v.auto || v.direct {
				t.Fatal("invalid automatic discovery scope", role, mode)
			}
			for _, sub := range [][2]string{{"443", "8000"}, {mode, "wan-direct"}, {"trial-1.x.", ""}, {"trial-1.x.", "foo.."}, {"trial-1.x.", "-foo."}, {"pinggy-free.link", "pinggy-free.link.invalid"}, {"trial-1.x.", strings.Repeat("x", 64) + "."}} {
				if _, ok := parse(strings.Replace(line, sub[0], sub[1], 1)); ok {
					t.Error("accepted bad TLS name or port", sub)
				}
			}
		}
	}
}

func TestTL4SelfHosted(t *testing.T) {
	const addr = "1.2.3.4"
	pin := strings.Repeat("ab", 32)
	for _, role := range []string{"host", "pad"} {
		for _, label := range []string{"ip", "udp"} {
			good := role + " wan-auto 8443 " + addr + " " + pin + " abcdefgh12345678 " + label
			for _, port := range []string{"443", "1024", "8443", "65535"} {
				v, ok := parse(strings.Replace(good, "8443", port, 1))
				if !ok || !v.auto || v.direct || !v.endpoint.Auto443 || v.endpoint.ServerName != label {
					t.Errorf("valid IP invite rejected for %s on port %s", role, port)
				}
			}
			for _, sub := range [][2]string{
				{"wan-auto", "wan-relay"}, {"wan-auto", "wan-direct"}, {" " + label, " " + strings.ToUpper(label)},
				{" " + label, " " + label + "."}, {" " + label, " " + addr}, {" " + label, " example.pinggy.io"},
				{"8443", "4430x"}, {"8443", "08443"}, {"8443", "0"}, {"8443", "22"},
				{"8443", "1023"}, {"8443", "65536"}, {pin, strings.ToUpper(pin)}, {pin, pin[2:]},
				{addr, "10.1.2.3"}, {addr, "172.31.255.255"}, {addr, "192.168.1.2"},
				{addr, "100.64.0.2"}, {addr, "::ffff:1.2.3.4"}, {addr, "127.0.0.1"}, {addr, "192.0.2.3"},
			} {
				if _, ok := parse(strings.Replace(good, sub[0], sub[1], 1)); ok {
					t.Error("invalid self-hosted invitation accepted", sub)
				}
			}
		}
	}
}

func TestDirectPreference(t *testing.T) {
	v := invite{auto: true, endpoint: mesh.Endpoint{Auto443: true}}
	p := mesh.Identity{ID: "one", IP: netip.MustParseAddr("100.64.0.2")}
	relay := mesh.Path{Region: 999}
	direct := mesh.Path{Direct: true}
	now := time.Unix(1234, 0)
	var c routeChoice
	if c.accept(v, p, relay, now) || c.accept(v, p, relay, now.Add(directGrace-1)) ||
		!c.accept(v, p, direct, now.Add(time.Millisecond)) || !c.accept(v, p, relay, now.Add(directGrace)) {
		t.Fatal("direct must win immediately and relay only after the grace interval")
	}
	p.ID = "two"
	if c.accept(v, p, relay, now.Add(time.Minute)) {
		t.Fatal("must not reuse another peer's grace interval")
	}
	v.endpoint.Auto443 = false
	if !c.accept(v, p, relay, now) || !c.accept(v, p, direct, now) {
		t.Fatal("legacy auto must accept both paths immediately")
	}
	v.auto = false
	for _, v.direct = range []bool{true, false} {
		if c.accept(v, p, relay, now) == v.direct || c.accept(v, p, direct, now) != v.direct {
			t.Fatal("explicit path selection not honored")
		}
	}
}
