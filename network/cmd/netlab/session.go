package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"time"

	mesh "touchlab.local/network"
)

// Exercise the exact socket retained by the helpers, while both realtime
// ports are open. No user input or screen data is involved.
func (p peers) sessionSmoke(ctx context.Context) error {
	setup, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	type result struct {
		stream *mesh.Session
		err    error
	}
	ready := make(chan result, 1)
	go func() {
		stream, err := p.host.OpenSession(setup, mesh.Host, p.pad.Identity())
		ready <- result{stream, err}
	}()
	pad, err := p.pad.OpenSession(setup, mesh.Tablet, p.host.Identity())
	if err == nil {
		defer pad.Close()
	} else {
		cancel()
	}
	mac := <-ready
	if mac.err != nil {
		return mac.err
	}
	defer mac.stream.Close()
	if err != nil {
		return err
	}
	cancel() // setup deadline cannot terminate the active session
	start := time.Now()
	for _, size := range []int{mesh.MinSealed, 68, 88, mesh.MaxSealed} {
		packet := make([]byte, size)
		rand.Read(packet)
		for _, pair := range [][2]*mesh.Session{{pad, mac.stream}, {mac.stream, pad}} {
			if err := pair[0].Keepalive(); err != nil {
				return err
			}
			if err := pair[0].Send(packet, time.Now().Add(mesh.SessionDeadline)); err != nil {
				return err
			}
			received, err := pair[1].Receive()
			if err != nil {
				return err
			}
			if !bytes.Equal(packet, received) {
				return errors.New("ordered stream payload mismatch")
			}
		}
	}
	fmt.Printf("PASS  ordered session TCP, 28/68/88/8192 bytes, both directions, four round trips in %v\n", time.Since(start).Round(time.Microsecond))
	return nil
}
