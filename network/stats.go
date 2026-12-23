package mesh

import (
	"context"
	"errors"
	"strconv"
	"strings"
)

// Bytes reports tsnet's node-wide wire counters. It does not estimate
// end-to-end latency or count decoded/displayed frames.
type Bytes struct{ Direct, Relay, Other uint64 }

func (b Bytes) Since(earlier Bytes) (Bytes, error) {
	if b.Direct < earlier.Direct || b.Relay < earlier.Relay || b.Other < earlier.Other {
		return Bytes{}, errors.New("tsnet wire counters reset")
	}
	return Bytes{b.Direct - earlier.Direct, b.Relay - earlier.Relay, b.Other - earlier.Other}, nil
}

// Each sample is from one isolated node. Count received bytes, not both ends
// of the same packet. The pinned version exposes exactly one path label.
func inbound(raw string) (Bytes, error) {
	var b Bytes
	found := false
	for line := range strings.SplitSeq(raw, "\n") {
		rest, ok := strings.CutPrefix(line, `tailscaled_inbound_bytes_total{path="`)
		if !ok {
			continue
		}
		path, value, ok := strings.Cut(rest, `"}`)
		if !ok {
			return Bytes{}, errors.New("invalid tsnet path metric")
		}
		n, err := strconv.ParseUint(strings.TrimSpace(value), 10, 64)
		if err != nil {
			return Bytes{}, err
		}
		found = true
		switch path {
		case "direct_ipv4", "direct_ipv6":
			b.Direct += n
		case "derp":
			b.Relay += n
		default:
			b.Other += n
		}
	}
	if !found {
		return Bytes{}, errors.New("no tsnet inbound path metrics")
	}
	return b, nil
}

func (n *Node) Received(ctx context.Context) (Bytes, error) {
	lc, err := n.server.LocalClient()
	if err != nil {
		return Bytes{}, err
	}
	raw, err := lc.UserMetrics(ctx)
	if err != nil {
		return Bytes{}, err
	}
	return inbound(string(raw))
}
