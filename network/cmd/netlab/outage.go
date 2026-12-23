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
	"time"

	mesh "touchlab.local/network"
)

// Keep the exact same sockets open while the parent stops only its own lab.
// Prove both directions are working before treating a timeout as evidence.
func (p peers) outage(ctx context.Context) error {
	c, err := p.open(ctx, mesh.Control)
	if err != nil {
		return err
	}
	defer c.close()
	v, err := p.open(ctx, mesh.Video)
	if err != nil {
		return err
	}
	defer v.close()
	paths := []struct {
		send, recv *mesh.Port
		size       int
	}{
		{c.pad, c.host, 88}, {c.host, c.pad, 68}, {v.pad, v.host, 68}, {v.host, v.pad, mesh.MaxPacket},
	}
	exchange := func(expect bool) error {
		for _, path := range paths {
			data := make([]byte, path.size)
			rand.Read(data)
			if err := path.recv.SetReadDeadline(time.Now().Add(800 * time.Millisecond)); err != nil {
				return err
			}
			if err := path.send.Send(data); err != nil {
				return err
			}
			var buf [mesh.MaxPacket + 1]byte
			n, err := path.recv.Receive(buf[:])
			if !expect {
				// gVisor may return a net.Error timeout distinct from os.ErrDeadlineExceeded.
				var timeout net.Error
				if n != 0 || !errors.As(err, &timeout) || !timeout.Timeout() {
					return fmt.Errorf("expected timeout without local relay, got %d bytes, %v", n, err)
				}
				continue
			}
			if err != nil {
				return err
			}
			if !bytes.Equal(data, buf[:n]) {
				return errors.New("unexpected payload across service stop")
			}
		}
		return nil
	}
	if err := exchange(true); err != nil {
		return fmt.Errorf("precondition: %w", err)
	}
	fmt.Println("TOUCHLAB_STOP_LAB")
	ack := make(chan string, 1)
	go func() { line, _ := bufio.NewReader(os.Stdin).ReadString('\n'); ack <- line }()
	select {
	case line := <-ack:
		if line != "STOPPED\n" {
			return errors.New("parent did not confirm service shutdown")
		}
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(8 * time.Second):
		return errors.New("service stop timed out")
	}
	if err := exchange(p.direct); err != nil {
		return err
	}
	if p.direct {
		time.Sleep(time.Second)
		if err := exchange(true); err != nil {
			return err
		}
		fmt.Println("PASS  existing direct channels deliver both ways after local control + DERP shutdown")
	} else {
		fmt.Println("PASS  all four directions time out after local control + DERP shutdown with direct UDP disabled")
	}
	return nil
}
