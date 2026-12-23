// netlab starts two isolated userspace nodes and runs the existing encrypted
// Swift/JVM preview over them. No device, display capture or input injection.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"tailscale.com/envknob"
	mesh "touchlab.local/network"
)

type peers struct {
	host, pad *mesh.Node
	direct    bool
}

func (p peers) check(ctx context.Context) error {
	for _, side := range [][2]*mesh.Node{{p.host, p.pad}, {p.pad, p.host}} {
		path, err := side[0].Probe(ctx, side[1].Identity())
		if err != nil {
			return err
		}
		if path.Direct != p.direct {
			return errors.New("expected path not active")
		}
		label := "direct"
		if !path.Direct {
			label = fmt.Sprintf("local DERP %d", path.Region)
		}
		fmt.Printf("PATH  %s -> %s  %s  %s\n", side[0].Identity().IP, side[1].Identity().IP, label, path.RTT.Round(time.Microsecond))
	}
	return nil
}

func (p peers) warm(ctx context.Context) error {
	var latest error
	for ctx.Err() == nil {
		round, cancel := context.WithTimeout(ctx, 2*time.Second)
		latest = p.check(round)
		cancel()
		if latest == nil {
			return nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	return fmt.Errorf("path not ready: %w", latest)
}

func (p peers) measured(ctx context.Context, folder, test string) error {
	nodes := []*mesh.Node{p.host, p.pad}
	var start [2]mesh.Bytes
	for i, n := range nodes {
		b, err := n.Received(ctx)
		if err != nil {
			return err
		}
		start[i] = b
	}
	if err := p.exercise(ctx, folder, test); err != nil {
		return err
	}
	for i, n := range nodes {
		b, err := n.Received(ctx)
		if err != nil {
			return err
		}
		diff, err := b.Since(start[i])
		if err != nil {
			return err
		}
		fmt.Printf("WIRE  %s %s received direct=%d derp=%d other=%d bytes\n", test, []string{"Mac", "tablet"}[i], diff.Direct, diff.Relay, diff.Other)
		if diff.Other > 0 || (p.direct && (diff.Direct == 0 || diff.Relay > 0)) || (!p.direct && (diff.Relay == 0 || diff.Direct > 0)) {
			return errors.New("unexpected or mixed data path")
		}
	}
	return nil
}

func run(ctx context.Context) error {
	outage := flag.Bool("outage", false, "check active channels after the temporary Headscale and relay stop")
	mode := flag.String("path", "direct", "direct or relay")
	folder := flag.String("probes", ".build/mesh/probes", "directory built by tools/mesh/build-probes.sh")
	flag.Parse()
	if *mode != "direct" && *mode != "relay" {
		return errors.New("invalid path")
	}
	// Debug switches are confined to this test process. Never reconfigure a
	// system VPN, a gateway, or the user's running app to simulate a relay.
	envknob.Setenv("TS_DISABLE_PORTMAPPER", "true")
	force := fmt.Sprint(*mode == "relay")
	envknob.Setenv("TS_DEBUG_ALWAYS_USE_DERP", force)
	envknob.Setenv("TS_DEBUG_NEVER_DIRECT_UDP", force)
	envknob.Setenv("TS_DEBUG_USE_DERP_ADDR", "")
	envknob.Setenv("TS_DEBUG_USE_DERP_HTTP", "false")

	control := os.Getenv("TOUCHLAB_CONTROL_URL")
	hostKey, padKey := os.Getenv("TOUCHLAB_HOST_KEY"), os.Getenv("TOUCHLAB_PAD_KEY")
	os.Unsetenv("TOUCHLAB_HOST_KEY")
	os.Unsetenv("TOUCHLAB_PAD_KEY")
	if hostKey == "" || padKey == "" || hostKey == padKey {
		return errors.New("start with two distinct temporary Headscale credentials")
	}
	work, err := os.MkdirTemp("", "touchlab-nodes-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	join := func(name, key string) (*mesh.Node, error) {
		c, cancel := context.WithTimeout(ctx, 18*time.Second)
		defer cancel()
		dir := filepath.Join(work, name)
		if err := os.Mkdir(dir, 0700); err != nil {
			return nil, err
		}
		return mesh.JoinLab(c, control, dir, name, key)
	}
	host, err := join("touchlab-mac", hostKey)
	if err != nil {
		return fmt.Errorf("Mac: %w", err)
	}
	defer host.Close()
	pad, err := join("touchlab-pad", padKey)
	if err != nil {
		return fmt.Errorf("tablet: %w", err)
	}
	defer pad.Close()
	pair := peers{host, pad, *mode == "direct"}
	c, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if err := pair.warm(c); err != nil {
		return err
	}
	wrong := pad.Identity()
	wrong.ID = "unregistered-test-id"
	if port, err := host.Open(ctx, mesh.Host, mesh.Control, wrong); err == nil {
		port.Close()
		return errors.New("mismatched device identity accepted")
	}
	wrong = pad.Identity()
	wrong.IP = netip.MustParseAddr("100.127.255.254")
	if port, err := host.Open(ctx, mesh.Host, mesh.Video, wrong); err == nil {
		port.Close()
		return errors.New("mismatched device IP accepted")
	}
	fmt.Println("PASS  independent registrations, local relay map and identity check")
	if err := pair.smoke(ctx); err != nil {
		return err
	}
	for _, test := range flag.Args() {
		switch test {
		case "gesture", "video", "pointer", "burst":
		default:
			return errors.New("unknown test")
		}
		if err := pair.measured(ctx, *folder, test); err != nil {
			return fmt.Errorf("%s: %w", test, err)
		}
		r, stop := context.WithTimeout(ctx, 4*time.Second)
		err := pair.check(r)
		stop()
		if err != nil {
			return err
		}
	}
	if *outage {
		return pair.outage(ctx)
	}
	return nil
}

func main() {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if err := run(ctx); err != nil {
		fmt.Fprintln(os.Stderr, "FAIL ", err)
		os.Exit(1)
	}
}
