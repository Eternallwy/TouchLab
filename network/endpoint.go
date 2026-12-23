package mesh

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/netip"
	"regexp"
	"strings"
	"sync/atomic"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

// Endpoint is obtained out of band from the same invitation as the one-use
// enrollment key. The per-run certificate covers both control and DERP.
type Endpoint struct {
	// TL4 routing label. The literals "ip" and "udp" select a pinned self-hosted
	// relay. Never pass that marker to DNS, TLS or a proxy as a hostname.
	ServerName string
	Auto443    bool // Only an explicit TL4 wan-auto invitation permits STUN.

	OriginPort  uint16 // Only for a host running its own TLS endpoint.
	Address     netip.AddrPort
	Fingerprint string
}

func ValidEndpointIP(ip netip.Addr) bool {
	if !ip.Is4() || !ip.IsGlobalUnicast() {
		return false
	}
	for _, p := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4"} {
		if netip.MustParsePrefix(p).Contains(ip) {
			return false
		}
	}
	return true
}

var hostLabel = regexp.MustCompile("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")

func (e Endpoint) hostname() string {
	if e.ServerName != "" && e.ServerName != "ip" && e.ServerName != "udp" {
		return e.ServerName
	}
	return e.Address.Addr().String()
}

var (
	ErrTCP          = errors.New("no TCP connection")
	ErrTLS          = errors.New("session TLS validation failed")
	ErrControl      = errors.New("authenticated endpoint did not complete enrollment")
	ErrRelayPending = errors.New("assigned private address, relay not ready")
	ErrTopology     = errors.New("unexpected session relay configuration")
)

func (e Endpoint) Valid() bool {
	if e.Auto443 && e.ServerName == "" {
		return false
	}
	if h := e.ServerName; h == "ip" || h == "udp" {
		if !e.Auto443 || e.Address.Addr().IsPrivate() || (e.Address.Port() != 443 && e.Address.Port() < 1024) {
			return false
		}
	} else if h != "" {
		if e.Address.Port() != 443 || len(h) > 126 || !(strings.HasSuffix(h, ".pinggy-free.link") || strings.HasSuffix(h, ".pinggy.link") || strings.HasSuffix(h, ".pinggy.io")) {
			return false
		}
		for _, label := range strings.Split(h, ".") {
			if !hostLabel.MatchString(label) {
				return false
			}
		}
	}
	raw, err := hex.DecodeString(e.Fingerprint)
	return err == nil && len(raw) == sha256.Size && hex.EncodeToString(raw) == e.Fingerprint && e.Address.Port() != 0 && ValidEndpointIP(e.Address.Addr())
}

func (e Endpoint) verify(cs tls.ConnectionState) error {
	if len(cs.PeerCertificates) == 0 {
		return errors.New("missing server certificate")
	}
	leaf := cs.PeerCertificates[0]
	sum := sha256.Sum256(leaf.Raw)
	if hex.EncodeToString(sum[:]) != e.Fingerprint {
		return errors.New("wrong session certificate")
	}
	roots := x509.NewCertPool()
	roots.AddCert(leaf)
	if err := leaf.VerifyHostname(e.Address.Addr().String()); err != nil {
		return err
	}
	_, err := leaf.Verify(x509.VerifyOptions{Roots: roots, DNSName: e.hostname()})
	return err
}

// The application does not install a device-wide CA. The local control
// listener speaks the same protocol as the original local test. Only a
// connection authenticated by the pin and IP SAN receives the client bytes.
func (e Endpoint) proxy(ctx context.Context, c net.Conn, progress *atomic.Uint32) {
	defer c.Close()
	config := &tls.Config{ServerName: e.hostname(),
		MinVersion: tls.VersionTLS12,
		// Trust only the explicitly pinned session leaf, never ambient roots.
		InsecureSkipVerify: true, VerifyConnection: e.verify,
	}
	startup, end := context.WithTimeout(ctx, 6*time.Second)
	target := e.Address
	if e.OriginPort != 0 {
		target = netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), e.OriginPort)
	}
	defer end()
	raw, err := new(net.Dialer).DialContext(startup, "tcp4", target.String())
	if err != nil {
		return
	}
	progress.CompareAndSwap(0, 1)
	defer raw.Close()
	remote := tls.Client(raw, config)
	if err = remote.HandshakeContext(startup); err != nil {
		return
	}
	progress.Store(2)
	end()
	defer remote.Close()
	done := make(chan struct{}, 2)
	copyTo := func(to, from net.Conn) { _, _ = io.Copy(to, from); done <- struct{}{} }
	go copyTo(c, remote)
	go copyTo(remote, c)
	select {
	case <-ctx.Done():
	case <-done:
	}
}

type joinStatus interface {
	StatusWithoutPeers(context.Context) (*ipnstate.Status, error)
	CurrentDERPMap(context.Context) (*tailcfg.DERPMap, error)
}

func (e Endpoint) isTL4Tablet(name string) bool {
	return name == "touchlab-pad" && e.ServerName != "" && e.Valid()
}

// Up waits for Running, which may require a live DERP after enrollment.
// Inspect only the in-process local API. Never forward the raw errors.
func (e Endpoint) startupState(lc joinStatus) error {
	ctx, cancel := context.WithTimeout(context.Background(), 250*time.Millisecond)
	defer cancel()
	st, err := lc.StatusWithoutPeers(ctx)
	if err != nil || st == nil || st.BackendState != "Starting" || st.AuthURL != "" ||
		st.Self == nil || st.Self.ID == "" || !st.Self.InNetworkMap || !meshAddress(st).IsValid() {
		return ErrControl
	}
	dm, err := lc.CurrentDERPMap(ctx)
	if err != nil || dm == nil || len(dm.Regions) == 0 {
		return ErrControl
	}
	if _, err := pinnedRegion(dm, e); err != nil {
		return ErrTopology
	}
	return ErrRelayPending
}

// Only after Up has failed. A second Up on the same tsnet.Server reopens
// the local state watch without restarting enrollment or extending its budget.
func (e Endpoint) resumeStartup(ctx context.Context, lc joinStatus, up func(context.Context) (*ipnstate.Status, error)) (*ipnstate.Status, error) {
	if ctx.Err() == context.Canceled {
		return nil, ErrControl
	}
	state := e.startupState(lc)
	deadline, bounded := ctx.Deadline()
	if state != ErrRelayPending || !bounded || ctx.Err() != nil || !time.Now().Before(deadline) {
		return nil, state
	}
	st, err := up(ctx)
	if err == nil {
		return st, nil
	}
	if ctx.Err() == context.Canceled {
		return nil, ErrControl
	}
	return nil, e.startupState(lc)
}

// JoinEndpoint uses a pinned control and relay endpoint. The optional
// TL4 discovery node also carries an explicit address, not a DNS fallback.
func JoinEndpoint(ctx context.Context, dir, name, auth string, e Endpoint) (*Node, error) {
	if !e.Valid() {
		return nil, errors.New("invalid endpoint")
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	var progress atomic.Uint32
	lifetime, cancel := context.WithCancel(context.Background())
	stop := func() { cancel(); listener.Close() }
	go func() {
		slots := make(chan struct{}, 16)
		for {
			c, err := listener.Accept()
			if err != nil {
				return
			}
			select {
			case slots <- struct{}{}:
				go func() { defer func() { <-slots }(); e.proxy(lifetime, c, &progress) }()
			default:
				c.Close()
			}
		}
	}()
	n, err := join(ctx, "http://"+listener.Addr().String(), dir, name, auth, e, netip.Addr{})
	if err != nil {
		stop()
		switch progress.Load() {
		case 0:
			return nil, ErrTCP
		case 1:
			return nil, ErrTLS
		default:
			if err == ErrTopology || err == ErrRelayPending {
				return nil, err
			}
			return nil, ErrControl
		}
	}
	n.stop = stop
	return n, nil
}
