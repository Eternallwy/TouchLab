// A single-session, in-app endpoint. Only the parent pipe carries credentials.
package main

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"tailscale.com/envknob"
	"tailscale.com/net/netmon"
	mesh "touchlab.local/network"
)

type invite struct {
	role     mesh.Role
	direct   bool
	auto     bool
	endpoint mesh.Endpoint
	mac, pad netip.Addr
	port     uint16
	key      string
}

func port(s string) uint16 {
	u, err := strconv.ParseUint(s, 10, 16)
	if err != nil || strconv.Itoa(int(u)) != s {
		return 0
	}
	return uint16(u)
}

var keyPattern = regexp.MustCompile("^[a-zA-Z0-9_-]{16,192}$")

func parse(line string) (invite, bool) {
	var v invite
	f := strings.Split(line, " ")
	if (len(f) != 6 && (len(f) != 7 || (f[1] != "wan-relay" && f[1] != "wan-auto") || f[6] == "")) || !keyPattern.MatchString(f[5]) {
		return v, false
	}
	switch f[0] {
	case "host":
		v.role = mesh.Host
	case "pad":
		v.role = mesh.Tablet
	default:
		return v, false
	}
	v.direct = f[1] == "direct" || f[1] == "wan-direct"
	v.mac, _ = netip.ParseAddr(f[3])
	v.pad, _ = netip.ParseAddr(f[4])
	v.port = port(f[2])
	v.key = f[5]
	switch f[1] {
	case "wan-auto", "wan-direct", "wan-relay":
		v.auto = f[1] == "wan-auto"
		v.endpoint = mesh.Endpoint{Address: netip.AddrPortFrom(v.mac, v.port), Fingerprint: f[4]}
		if len(f) == 7 {
			v.endpoint.ServerName = f[6]
			v.endpoint.Auto443 = v.auto
		}
		return v, v.endpoint.Valid()
	case "direct", "relay":
	default:
		return v, false
	}
	return v, v.port != 0 && v.mac.Is4() && v.pad.Is4() && v.mac.IsPrivate() && v.pad.IsPrivate() && v.mac != v.pad
}

// Android restricts interface enumeration for apps. Check the route selected
// by the OS (UDP connect sends no data), then advertise only the selected
// local address. Do not publish unrelated VPN, cellular or virtual addresses.
func selectInterface(v invite) bool {
	local, remote := v.mac, v.pad
	if v.role == mesh.Tablet {
		local, remote = remote, local
	}
	if v.endpoint.Fingerprint != "" {
		remote = v.mac
	}
	// Do not retain the invitation or key in netmon's process-wide closure.
	// Re-evaluate the OS route on TL4 auto network changes. The local
	// control proxy is never the destination for route selection.
	chosen, err := routed(remote)
	if v.endpoint.Fingerprint != "" {
		local = chosen
	}
	if err != nil || !chosen.Is4() || chosen.IsLoopback() || chosen != local {
		return false
	}
	auto443 := v.endpoint.Auto443
	netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) {
		ip := local
		if auto443 {
			addr, err := routed(remote)
			if err != nil || !addr.Is4() || addr.IsLoopback() {
				return nil, err
			}
			ip = addr
		}
		return []netmon.Interface{{
			Interface: &net.Interface{Index: 1, Name: "wlan0", MTU: 1500, Flags: net.FlagUp | net.FlagRunning | net.FlagBroadcast},
			AltAddrs:  []net.Addr{&net.IPNet{IP: ip.AsSlice(), Mask: net.CIDRMask(32, 32)}},
		}}, nil
	})
	return true
}

// Start the authenticated sync on the first verified path. In auto mode
// tsnet continues discovery during sync, even if DERP replied first.
func (v invite) accepts(path mesh.Path) bool {
	return v.auto || path.Direct == v.direct
}

func peer(ctx context.Context, n *mesh.Node, name string, v invite) (mesh.Identity, bool, string) {
	code := "nopeer"
	for ctx.Err() == nil {
		round, end := context.WithTimeout(ctx, 2*time.Second)
		p, ok := n.Remote(round, name)
		if ok {
			code = "path"
			route, err := n.Probe(round, p)
			if err == nil && v.accepts(route) {
				end()
				return p, route.Direct, ""
			}
		}
		end()
		select {
		case <-ctx.Done():
		case <-time.After(150 * time.Millisecond):
		}
	}
	return mesh.Identity{}, false, code
}

func joinFailure(role mesh.Role, err error) string {
	if role == mesh.Tablet {
		switch err {
		case mesh.ErrTCP:
			return "unreachable"
		case mesh.ErrTLS:
			return "tls"
		case mesh.ErrControl:
			return "control"
		case mesh.ErrRelayPending:
			return "relaypending"
		case mesh.ErrTopology:
			return "topology"
		}
	}
	return "registration"
}

func run(ctx context.Context, stop context.CancelFunc, s *bufio.Scanner, v invite) string {
	if !selectInterface(v) {
		return "path"
	}
	if v.role == mesh.Host && v.endpoint.Valid() {
		primary, proxy := os.Getenv("TOUCHLAB_ORIGIN_PORT"), os.Getenv("TOUCHLAB_PROXY_PORT")
		if primary != "" || proxy != "" {
			if port(primary) == 0 || port(proxy) == 0 || primary == proxy {
				return "invalid"
			}
			v.endpoint.OriginPort = port(primary)
			os.Setenv("HTTPS_PROXY", "http://127.0.0.1:"+proxy)
			os.Setenv("NO_PROXY", "127.0.0.1,localhost")
		}
	}
	force := strconv.FormatBool(!v.direct && !v.auto)
	envknob.Setenv("TS_DISABLE_PORTMAPPER", "true")
	envknob.Setenv("TS_DEBUG_ALWAYS_USE_DERP", "false")
	envknob.Setenv("TS_DEBUG_NEVER_DIRECT_UDP", force)
	envknob.Setenv("TS_DEBUG_OMIT_LOCAL_ADDRS", "false")
	envknob.Setenv("TS_DEBUG_PRETENDPOINT", "")
	envknob.Setenv("TS_DEBUG_USE_DERP_ADDR", "")
	envknob.Setenv("TS_DEBUG_USE_DERP_HTTP", "false")
	return serveEndpoint(ctx, stop, s, v, joinEndpoint)
}

func joinEndpoint(ctx context.Context, dir, name string, v invite) (*mesh.Node, error) {
	if v.endpoint.Fingerprint != "" {
		return mesh.JoinEndpoint(ctx, dir, name, v.key, v.endpoint)
	}
	return mesh.JoinDevice(ctx, fmt.Sprintf("http://127.0.0.1:%d", v.port), dir, name, v.key, v.mac, v.pad)
}

func serveEndpoint(ctx context.Context, stop context.CancelFunc, s *bufio.Scanner, v invite,
	join func(context.Context, string, string, invite) (*mesh.Node, error)) string {
	lanes := [2]lane{}
	configured := make(chan struct{})
	ordered := os.Getenv("TOUCHLAB_SESSION") == "1"
	var accepting atomic.Bool
	frames := make(chan sessionFrame, sessionQueue)
	go func() {
		defer stop()
		ready := false
		for s.Scan() {
			line := s.Text()
			if line == "STOP" {
				return
			}
			op, value, ok := strings.Cut(line, " ")
			if ok && op == "SESSION" && accepting.Load() {
				if !enqueueSession(frames, value) {
					return
				}
				continue
			}
			if !ok || v.role != mesh.Host {
				return
			}
			switch op {
			case "CONTROL":
				if !lanes[0].bind(port(value)) {
					return
				}
				if !ready {
					ready = true
					close(configured)
				}
			case "VIDEO":
				if !lanes[1].bind(port(value)) {
					return
				}
			default:
				return
			}
		}
	}()
	dir, err := os.MkdirTemp("", "touchmesh-")
	if err != nil {
		return "io"
	}
	defer os.RemoveAll(dir)
	name, other := "touchlab-mac", "touchlab-pad"
	if v.role == mesh.Tablet {
		name, other = other, name
	}
	init, end := context.WithTimeout(ctx, 18*time.Second)
	n, err := join(init, dir, name, v)
	end()
	if err != nil {
		return joinFailure(v.role, err)
	}
	defer n.Close()
	if v.endpoint.ServerName == "udp" {
		stopAdvertising := n.AdvertiseCandidates(nativeCandidate(v.mac))
		defer stopAdvertising()
	}
	fmt.Println("UP")
	wait := 140 * time.Second
	if v.role == mesh.Tablet {
		wait = 24 * time.Second
	}
	warm, end := context.WithTimeout(ctx, wait)
	p, direct, code := peer(warm, n, other, v)
	end()
	if code != "" {
		return code
	}
	// Close mesh ports before waiting for backup workers: a stalled
	// secondary WriteTo must also unblock on session teardown.
	var relay *udpRelay
	defer func() {
		if relay != nil {
			relay.close()
		}
	}()
	var ports [2]int
	for i, ch := range []mesh.Channel{mesh.Control, mesh.Video} {
		l := &lanes[i]
		l.wire, err = n.Open(ctx, v.role, ch, p)
		if err != nil {
			return "channel"
		}
		defer l.wire.Close()
		l.sock, err = net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			return "io"
		}
		defer l.sock.Close()
		if v.role == mesh.Tablet {
			ports[i] = l.sock.LocalAddr().(*net.UDPAddr).Port
		}
	}
	if v.role == mesh.Host {
		select {
		case <-ctx.Done():
			return ""
		case <-configured:
		case <-time.After(5 * time.Second):
			return "io"
		}
	}
	syncCtx, end := context.WithTimeout(ctx, 18*time.Second)
	var stream *mesh.Session
	if ordered {
		stream, err = n.OpenSession(syncCtx, v.role, p)
	} else {
		err = n.Synchronize(syncCtx, v.role, p)
	}
	end()
	if err != nil {
		if v.role == mesh.Tablet {
			return "handshaketimeout"
		}
		return "channel"
	}
	if stream != nil {
		defer stream.Close()
	}
	// Do not contact the UDP relay before authenticated peer synchronization.
	var udpReady <-chan struct{}
	if v.endpoint.ServerName == "udp" {
		relay = openRelay(ctx, v, &lanes)
		udpReady = relay.ready
		if !direct {
			n.RefreshDiscovery()
		}
		relay.wg.Go(func() { relay.checkDirect(relay.ctx, n, p, direct) })
	}
	// Overlap relay validation with mesh settling. An unavailable optional
	// relay must not add another timeout to the already synchronized path.
	select {
	case <-ctx.Done():
		return ""
	case <-udpReady:
	case <-time.After(400 * time.Millisecond):
	}
	start, err := n.Received(ctx)
	if err != nil {
		return "io"
	}
	if v.endpoint.Auto443 {
		snapshot, done := context.WithTimeout(ctx, 250*time.Millisecond)
		configured, candidate := n.Discovery(snapshot)
		done()
		switch {
		case candidate:
			fmt.Println("DISCOVERY 1 1")
		case configured:
			fmt.Println("DISCOVERY 1 0")
		default:
			fmt.Println("DISCOVERY 0 0")
		}
	}
	if relay != nil {
		fmt.Println("UDP", relay.fast())
	}
	for i, ch := range []mesh.Channel{mesh.Control, mesh.Video} {
		l := &lanes[i]
		go func() { defer stop(); l.send(v.role, ch, relay) }()
		go func() { defer stop(); l.deliver(ch, relay) }()
	}
	output := &outputPipe{writer: os.Stdout}
	accepting.Store(ordered)
	fmt.Println("READY", ports[0], ports[1])
	if stream != nil {
		go func() { defer stop(); sendSession(ctx, stream, frames) }()
		go func() { defer stop(); receiveSession(ctx, stream, output) }()
	}
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
		case <-tick.C:
		}
		sample, done := context.WithTimeout(context.Background(), time.Second)
		b, err := n.Received(sample)
		done()
		if err != nil {
			return "io"
		}
		d, err := b.Since(start)
		if err != nil {
			return "io"
		}
		var group bytes.Buffer
		writeStats(&group, d, relay, func() mesh.P2PStats {
			sample, done := context.WithTimeout(ctx, 100*time.Millisecond)
			defer done()
			return n.P2P(sample, p)
		})
		if !output.publish(group.Bytes()) {
			return "io"
		}
		if ctx.Err() != nil {
			return ""
		}
	}
}

func writeStats(w io.Writer, d mesh.Bytes, relay *udpRelay, sample func() mesh.P2PStats) {
	var udp uint64
	if relay != nil {
		udp = relay.received.Load()
	}
	fmt.Fprintln(w, "STATS", d.Direct, d.Relay+udp, d.Other)
	if relay != nil {
		fmt.Fprintln(w, relay.statsLine(udp, d.Relay))
		// Legacy readers require an uninterrupted STATS/UDPSTATS pair.
		if os.Getenv("TOUCHLAB_ROUTE_STATS") == "1" {
			fmt.Fprintln(w, relay.routeLine())
			if os.Getenv("TOUCHLAB_P2P_STATS") == "1" {
				fmt.Fprintln(w, p2pLine(sample()))
			}
		}
	}
}

func main() {
	log.SetOutput(io.Discard)
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	scanner := bufio.NewScanner(os.Stdin)
	limit := 512
	if os.Getenv("TOUCHLAB_SESSION") == "1" {
		limit = sessionLine + 2
	}
	scanner.Buffer(make([]byte, 512), limit)
	if !scanner.Scan() {
		return
	}
	v, ok := parse(scanner.Text())
	if !ok {
		fmt.Println("ERROR invalid")
		return
	}
	if code := run(ctx, cancel, scanner, v); code != "" && ctx.Err() == nil {
		fmt.Println("ERROR", code)
	}
}
