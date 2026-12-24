package mesh

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"testing"
	"time"
)

func TestSyncRoles(t *testing.T) {
	for _, tt := range []struct {
		local   Role
		session bool
		remote  byte
		ok      bool
	}{
		{Host, false, 2, true}, {Tablet, false, 1, true},
		{Host, true, 0x82, true}, {Tablet, true, 0x81, true},
		{Host, true, 2, false}, {Tablet, false, 0x81, false},
		{Host, true, 0x81, false}, {Host, false, 0xff, false},
	} {
		a, b := net.Pipe()
		done := make(chan error, 1)
		go func() { done <- syncRoles(a, tt.local, tt.session) }()
		var data [1]byte
		if _, err := io.ReadFull(b, data[:]); err != nil {
			t.Fatal(err)
		}
		if Role(data[0]&127) != tt.local || (data[0]&128 != 0) != tt.session {
			t.Fatal("bad mode")
		}
		if _, err := b.Write([]byte{tt.remote}); err != nil {
			t.Fatal(err)
		}
		if (<-done == nil) != tt.ok {
			t.Errorf("incorrect agreement %+v", tt)
		}
		a.Close()
		b.Close()
	}
}

func TestSessionFrames(t *testing.T) {
	a, b := net.Pipe()
	defer a.Close()
	defer b.Close()
	left, right := Session{a}, Session{b}
	for _, size := range []int{0, MinSealed - 1, MaxSealed + 1} {
		if !errors.Is(left.Send(make([]byte, size), time.Now()), errFrame) {
			t.Fatal("bad frame allowed")
		}
	}
	if left.Send(make([]byte, MinSealed), time.Now()) == nil {
		t.Fatal("expired frame delivered")
	}
	for _, size := range []int{MinSealed, MaxSealed} {
		data := bytes.Repeat([]byte{0x4a}, size)
		done := make(chan error, 1)
		go func() {
			err := left.Keepalive()
			if err == nil {
				err = left.Send(data, time.Now().Add(SessionDeadline))
			}
			done <- err
		}()
		output, err := right.Receive()
		if err != nil || !bytes.Equal(output, data) {
			t.Fatal("bad frame", err)
		}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

func TestSessionInvalidAndTruncatedRead(t *testing.T) {
	for _, size := range []uint16{1, MinSealed - 1, MaxSealed + 1, 65535, MinSealed} {
		a, b := net.Pipe()
		stream := Session{b}
		go func() {
			defer a.Close()
			var header [2]byte
			binary.BigEndian.PutUint16(header[:], size)
			a.Write(header[:1])
			a.Write(header[1:])
			if size == MinSealed {
				a.Write([]byte{42})
			}
		}()
		msg, err := stream.Receive()
		stream.Close()
		expected := errFrame
		if size == MinSealed {
			expected = io.ErrUnexpectedEOF
		}
		if !errors.Is(err, expected) || msg != nil {
			t.Fatal("invalid record", err)
		}
	}
}
