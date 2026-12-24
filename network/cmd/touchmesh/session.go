package main

import (
	"context"
	"encoding/base64"
	"io"
	"sync"
	"time"

	mesh "touchlab.local/network"
)

const (
	sessionQueue = 8
	sessionLine  = len("SESSION ") + 4*((mesh.MaxSealed+2)/3)
)

// Parent messages must be canonical standard Base64. The application
// authenticates ciphertext, direction, client and sequence before dispatch.
// Neither the application key nor the decoded text enters this helper.
type sessionFrame struct {
	sealed []byte
	expiry time.Time
}

func enqueueSession(q chan<- sessionFrame, encoded string) bool {
	if len(encoded) > base64.StdEncoding.EncodedLen(mesh.MaxSealed) {
		return false
	}
	sealed, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(sealed) < mesh.MinSealed || len(sealed) > mesh.MaxSealed ||
		base64.StdEncoding.EncodeToString(sealed) != encoded {
		return false
	}
	select {
	case q <- sessionFrame{sealed, time.Now().Add(mesh.SessionDeadline)}:
		return true
	default:
		// Never drop a frame then continue with a later edit.
		return false
	}
}

// Keep a cumulative stats group atomic even when its final P2P snapshot
// coincides with an incoming frame. Collect the snapshot outside this lock.
type outputPipe struct {
	mu     sync.Mutex
	writer io.Writer
}

func (p *outputPipe) publish(data []byte) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	n, err := p.writer.Write(data)
	return err == nil && n == len(data)
}

func sendSession(ctx context.Context, stream *mesh.Session, q <-chan sessionFrame) {
	tick := time.NewTicker(mesh.KeepaliveEvery)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case frame := <-q:
			if ctx.Err() != nil || stream.Send(frame.sealed, frame.expiry) != nil {
				return
			}
			tick.Reset(mesh.KeepaliveEvery)
		case <-tick.C:
			if stream.Keepalive() != nil {
				return
			}
		}
	}
}

func receiveSession(ctx context.Context, stream *mesh.Session, output *outputPipe) {
	for {
		sealed, err := stream.Receive()
		if err != nil || ctx.Err() != nil {
			return
		}
		line := base64.StdEncoding.AppendEncode([]byte("SESSION "), sealed)
		if !output.publish(append(line, '\n')) {
			return
		}
	}
}
