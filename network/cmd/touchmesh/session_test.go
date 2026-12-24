package main

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"strings"
	"sync"
	"testing"

	mesh "touchlab.local/network"
)

func TestParentFraming(t *testing.T) {
	valid := base64.StdEncoding.EncodeToString(make([]byte, mesh.MinSealed))
	q := make(chan sessionFrame, sessionQueue)
	for _, line := range []string{
		"", valid[:len(valid)-2], valid + " ", valid[:7] + "\r" + valid[7:],
		valid[:len(valid)-3] + "B==",
		base64.StdEncoding.EncodeToString(make([]byte, mesh.MinSealed-1)),
		base64.StdEncoding.EncodeToString(make([]byte, mesh.MaxSealed+1)),
		strings.Repeat("A", sessionLine+10),
	} {
		if enqueueSession(q, line) {
			t.Fatal("malformed parent frame accepted")
		}
	}
	for i := range sessionQueue {
		sealed := bytes.Repeat([]byte{byte(i)}, mesh.MaxSealed)
		line := base64.StdEncoding.EncodeToString(sealed)
		input := "SESSION " + line + "\n"
		scanner := bufio.NewScanner(strings.NewReader(input))
		scanner.Buffer(make([]byte, 512), sessionLine+2)
		if len(input) != sessionLine+1 || !scanner.Scan() || !enqueueSession(q, scanner.Text()[8:]) {
			t.Fatal("large frame not accepted")
		}
	}
	if enqueueSession(q, valid) {
		t.Fatal("congested pipe should reject, never discard the oldest")
	}
	for i := range sessionQueue {
		frame := <-q
		if !bytes.Equal(frame.sealed, bytes.Repeat([]byte{byte(i)}, mesh.MaxSealed)) {
			t.Fatal("wrong order")
		}
	}
}

func TestParentOutput(t *testing.T) {
	var output bytes.Buffer
	pipe := &outputPipe{writer: &output}
	var wg sync.WaitGroup
	const stats = "STATS 0 0 0\nUDPSTATS 0 0 0\nROUTE 0 0 0 0 0 0\nP2P 0 0 0 0 0 0\n"
	const record = "SESSION test\n"
	for range 32 {
		wg.Go(func() { pipe.publish([]byte(stats)) })
		wg.Go(func() { pipe.publish([]byte(record)) })
	}
	wg.Wait()
	if strings.Count(output.String(), stats) != 32 || strings.Count(output.String(), record) != 32 {
		t.Fatal("records interleaved")
	}
}
