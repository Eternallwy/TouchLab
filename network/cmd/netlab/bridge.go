package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	mesh "touchlab.local/network"
)

type ends struct{ host, pad *mesh.Port }

func (e ends) close() { e.host.Close(); e.pad.Close() }

func (p peers) open(ctx context.Context, ch mesh.Channel) (ends, error) {
	h, err := p.host.Open(ctx, mesh.Host, ch, p.pad.Identity())
	if err != nil {
		return ends{}, err
	}
	t, err := p.pad.Open(ctx, mesh.Tablet, ch, p.host.Identity())
	if err != nil {
		h.Close()
		return ends{}, err
	}
	return ends{h, t}, nil
}

func (p peers) smoke(ctx context.Context) error {
	control, err := p.open(ctx, mesh.Control)
	if err != nil {
		return err
	}
	defer control.close()
	video, err := p.open(ctx, mesh.Video)
	if err != nil {
		return err
	}
	defer video.close()
	for _, test := range []struct {
		from, to *mesh.Port
		n        int
	}{
		{control.pad, control.host, 88}, {control.host, control.pad, 68},
		{video.pad, video.host, 68}, {video.host, video.pad, mesh.MaxPacket},
	} {
		payload := make([]byte, test.n)
		rand.Read(payload)
		if err := test.from.Send(payload); err != nil {
			return err
		}
		if err := test.to.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
			return err
		}
		var buf [mesh.MaxPacket + 1]byte
		n, err := test.to.Receive(buf[:])
		if err != nil {
			return fmt.Errorf("UDP %d: %w", test.n, err)
		}
		if !bytes.Equal(buf[:n], payload) {
			return errors.New("bad UDP round trip")
		}
	}
	fmt.Println("PASS  control + video UDP, 68/88/1188 bytes, both directions")
	return p.sessionSmoke(ctx)
}

// Only the local lab needs loopback adaptation. Each port serves one fixed
// Swift socket and one JVM socket. No target is taken from packet contents.
type bridge struct {
	ends
	mac, tablet         *net.UDPConn
	hostAddr            *net.UDPAddr
	ch                  mesh.Channel
	group               sync.WaitGroup
	client              atomic.Pointer[net.UDPAddr]
	up, down, fragments atomic.Uint64
	closing             atomic.Bool
	failure             chan error
}

func (p peers) mapPort(ctx context.Context, ch mesh.Channel, port int) (*bridge, error) {
	e, err := p.open(ctx, ch)
	if err != nil {
		return nil, err
	}
	local := net.IPv4(127, 0, 0, 1)
	// Pin the source explicitly. A connected UDP socket on Darwin
	// reports ICMP errors if the receiver exits before a repeated BYE.
	mac, err := net.ListenUDP("udp4", &net.UDPAddr{IP: local})
	if err != nil {
		e.close()
		return nil, err
	}
	tablet, err := net.ListenUDP("udp4", &net.UDPAddr{IP: local})
	if err != nil {
		mac.Close()
		e.close()
		return nil, err
	}
	b := &bridge{ends: e, mac: mac, hostAddr: &net.UDPAddr{IP: local, Port: port}, tablet: tablet, ch: ch, failure: make(chan error, 1)}
	for _, atMac := range []bool{true, false} {
		b.group.Go(func() { b.pump(atMac, true) })
		b.group.Go(func() { b.pump(atMac, false) })
	}
	return b, nil
}

func (b *bridge) close() {
	b.closing.Store(true)
	b.mac.Close()
	b.tablet.Close()
	b.ends.close()
	b.group.Wait()
}

func (b *bridge) pump(atMac, outbound bool) {
	local, port, role := b.tablet, b.pad, mesh.Tablet
	if atMac {
		local, port, role = b.mac, b.host, mesh.Host
	}
	var buf [mesh.MaxPacket + 1]byte
	var err error
	for !b.closing.Load() {
		var n int
		if outbound {
			var src *net.UDPAddr
			n, src, err = local.ReadFromUDP(buf[:])
			if err != nil {
				break
			}
			if !src.IP.Equal(net.IPv4(127, 0, 0, 1)) || !b.ch.Allows(role, n) {
				continue
			}
			expected := b.hostAddr
			if !atMac {
				b.client.CompareAndSwap(nil, src)
				expected = b.client.Load()
			}
			if src.Port != expected.Port || !src.IP.Equal(expected.IP) {
				continue
			}
			err = port.Send(buf[:n])
		} else {
			n, err = port.Receive(buf[:])
			if err != nil {
				break
			}
			if atMac {
				_, err = local.WriteToUDP(buf[:n], b.hostAddr)
				if err == nil {
					b.up.Add(1)
				}
			} else if dst := b.client.Load(); dst != nil {
				_, err = local.WriteToUDP(buf[:n], dst)
				if err == nil {
					b.down.Add(1)
					if n > 68 {
						b.fragments.Add(1)
					}
				}
			}
		}
		if err != nil {
			break
		}
	}
	if err != nil && !b.closing.Load() {
		select {
		case b.failure <- err:
		default:
		}
	}
}

func (p peers) exercise(parent context.Context, dir, test string) error {
	ctx, cancel := context.WithTimeout(parent, 35*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, filepath.Join(dir, test))
	cmd.Stderr = os.Stderr
	cmd.WaitDelay = 2 * time.Second
	input, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	defer input.Close()
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err = cmd.Start(); err != nil {
		return err
	}
	var links []*bridge
	defer func() {
		for _, b := range links {
			b.close()
		}
	}()
	done := false
	defer func() {
		if !done {
			cancel()
			cmd.Wait()
		}
	}()
	scanner := bufio.NewScanner(out)
	for scanner.Scan() {
		text := scanner.Text()
		if !strings.HasPrefix(text, "TOUCHLAB_MAP ") {
			fmt.Println(text)
			continue
		}
		parts := strings.Fields(text)
		if len(parts) != 3 || len(links) >= 2 || parts[1] != []string{"control", "video"}[len(links)] {
			return errors.New("invalid port mapping sequence")
		}
		port, err := strconv.ParseUint(parts[2], 10, 16)
		if err != nil || port == 0 {
			return errors.New("invalid loopback port")
		}
		ch := []mesh.Channel{mesh.Control, mesh.Video}[len(links)]
		b, err := p.mapPort(ctx, ch, int(port))
		if err != nil {
			return err
		}
		links = append(links, b)
		if _, err = fmt.Fprintln(input, b.tablet.LocalAddr().(*net.UDPAddr).Port); err != nil {
			return err
		}
	}
	if err = scanner.Err(); err != nil {
		return err
	}
	done = true
	if err = cmd.Wait(); err != nil {
		return err
	}
	if len(links) != 2 {
		return errors.New("test bypassed mesh mapping")
	}
	for i, b := range links {
		select {
		case err := <-b.failure:
			return err
		default:
		}
		fmt.Printf("MESH  %s %s tablet→Mac %d, Mac→tablet %d, video payloads %d\n", test, []string{"control", "video"}[i], b.up.Load(), b.down.Load(), b.fragments.Load())
		if i == 1 && test == "gesture" {
			continue
		}
		if b.up.Load() == 0 || b.down.Load() == 0 || (i == 1 && b.fragments.Load() == 0) {
			return errors.New("missing bidirectional traffic through mesh")
		}
	}
	return nil
}
