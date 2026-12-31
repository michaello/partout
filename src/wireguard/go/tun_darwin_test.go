// SPDX-License-Identifier: MIT

package main

import (
	"errors"
	"os"
	"syscall"
	"testing"
	"time"

	"golang.zx2c4.com/wireguard/tun"
)

type testWriter struct {
	tun.Device
	write func([][]byte, int) (int, error)
}

func (w testWriter) Write(b [][]byte, offset int) (int, error) { return w.write(b, offset) }

func TestRetryOnlyUnwrittenPackets(t *testing.T) {
	var calls int
	w := testWriter{write: func(b [][]byte, offset int) (int, error) {
		calls++
		if offset != 4 {
			t.Fatal("offset changed")
		}
		if calls == 1 {
			return 1, &os.PathError{Op: "write", Path: "/dev/tun", Err: syscall.ENOSPC}
		}
		if len(b) != 1 || b[0][4] != 2 {
			t.Fatal("accepted prefix replayed")
		}
		return 1, nil
	}}
	q := queuedTun{Device: w, sleep: func(time.Duration) {}}
	n, err := q.Write([][]byte{{0, 0, 0, 0, 1}, {0, 0, 0, 0, 2}}, 4)
	if err != nil || n != 2 || calls != 2 {
		t.Fatal(n, err, calls)
	}
}

func TestBoundedStallRecovery(t *testing.T) {
	now := time.Unix(0, 0)
	var stalled, drained, calls int
	var failure error = syscall.ENOSPC
	w := testWriter{write: func(b [][]byte, _ int) (int, error) {
		calls++
		if failure == nil {
			return len(b), nil
		}
		return 0, failure
	}}
	q := queuedTun{Device: w, now: func() time.Time { return now },
		sleep: func(d time.Duration) { now = now.Add(d) }, stalled: func() { stalled++ }, drained: func() { drained++ }}
	send := func() {
		_, err := q.Write([][]byte{{1}}, 0)
		if !errors.Is(err, failure) {
			t.Fatal(err)
		}
	}
	send()
	if calls != 6 || now.Sub(time.Unix(0, 0)) != 31*time.Millisecond {
		t.Fatal("retry not bounded")
	}
	for range 120 {
		send()
	}
	now = now.Add(3 * time.Second)
	for range 120 {
		send()
	}
	failure = nil
	send()
	failure = syscall.ENOSPC
	for range 120 {
		send()
	}
	if stalled != 0 {
		t.Fatal("spurious recovery")
	}
	for range 50 {
		send()
	}
	if stalled != 1 {
		t.Fatal("missing or duplicate recovery", stalled)
	}
	failure = nil
	send()
	if drained != 1 {
		t.Fatal("missing drain event")
	}
	failure = syscall.EBADF
	calls = 0
	send()
	if calls != 1 {
		t.Fatal("retried unrelated error")
	}
}
