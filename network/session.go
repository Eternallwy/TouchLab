package mesh

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"time"
)

// TCP frames carry a sealed application message or a transport-only
// keepalive. A keepalive cannot reach the input or permission layer.
const (
	MinSealed       = 28
	MaxSealed       = 8192
	KeepaliveEvery  = 2 * time.Second
	SessionDeadline = 2 * time.Second
	idleLimit       = 9 * time.Second
)

var errFrame = errors.New("invalid session frame")

// One reader and one writer per session. An I/O error is terminal. A new
// session must pair again and must not resume or replay pending frames.
type Session struct{ conn net.Conn }

func (s *Session) Close() error { return s.conn.Close() }

func (s *Session) Send(sealed []byte, deadline time.Time) error {
	if len(sealed) < MinSealed || len(sealed) > MaxSealed {
		return errFrame
	}
	return s.write(sealed, deadline)
}

func (s *Session) Keepalive() error {
	return s.write(nil, time.Now().Add(SessionDeadline))
}

func (s *Session) write(sealed []byte, deadline time.Time) error {
	if !deadline.After(time.Now()) {
		return errors.New("expired session frame")
	}
	if err := s.conn.SetWriteDeadline(deadline); err != nil {
		return err
	}
	frame := make([]byte, 2+len(sealed))
	binary.BigEndian.PutUint16(frame, uint16(len(sealed)))
	copy(frame[2:], sealed)
	n, err := s.conn.Write(frame)
	if err == nil && n != len(frame) {
		return io.ErrShortWrite
	}
	return err
}

func (s *Session) Receive() ([]byte, error) {
	var header [2]byte
	for {
		if err := s.conn.SetReadDeadline(time.Now().Add(idleLimit)); err != nil {
			return nil, err
		}
		if _, err := io.ReadFull(s.conn, header[:1]); err != nil {
			return nil, err
		}
		if err := s.conn.SetReadDeadline(time.Now().Add(SessionDeadline)); err != nil {
			return nil, err
		}
		if _, err := io.ReadFull(s.conn, header[1:]); err != nil {
			return nil, err
		}
		size := int(binary.BigEndian.Uint16(header[:]))
		if size == 0 {
			continue
		}
		if size < MinSealed || size > MaxSealed {
			return nil, errFrame
		}
		sealed := make([]byte, size)
		if _, err := io.ReadFull(s.conn, sealed); err != nil {
			return nil, err
		}
		return sealed, nil
	}
}
