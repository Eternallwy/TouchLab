//go:build mesh_sessionlab

package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"log"
	"os"
	"strings"
	"testing"

	"tailscale.com/envknob"
	mesh "touchlab.local/network"
)

// Test-only subprocess. Production endpoint validation deliberately excludes
// loopback. Exercise the same helper after a local lab join, no WAN or UDP probe.
func TestPairingHelper(t *testing.T) {
	log.SetOutput(io.Discard)
	envknob.Setenv("TS_DISABLE_PORTMAPPER", "true")
	envknob.Setenv("TS_DEBUG_ALWAYS_USE_DERP", "true")
	envknob.Setenv("TS_DEBUG_NEVER_DIRECT_UDP", "true")
	s := bufio.NewScanner(os.Stdin)
	s.Buffer(make([]byte, 512), sessionLine+2)
	if !s.Scan() {
		t.Fatal("fixture is missing")
	}
	parts := strings.Split(s.Text(), " ")
	if len(parts) != 3 || port(parts[1]) == 0 || !keyPattern.MatchString(parts[2]) {
		t.Fatal("bad local fixture")
	}
	v := invite{role: mesh.Host, port: port(parts[1]), key: parts[2]}
	if parts[0] == "pad" {
		v.role = mesh.Tablet
	} else if parts[0] != "host" {
		t.Fatal("bad local role")
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	result := serveEndpoint(ctx, cancel, s, v, func(c context.Context, dir, name string, entry invite) (*mesh.Node, error) {
		return mesh.JoinLab(c, fmt.Sprintf("http://127.0.0.1:%d", entry.port), dir, name, entry.key)
	})
	if result != "" && ctx.Err() == nil {
		t.Fatal(result)
	}
}
