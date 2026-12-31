/* SPDX-License-Identifier: MIT
 *
 * Copyright (C) 2026 Davide De Rosa. All Rights Reserved.
 */

package main

/*
#cgo LDFLAGS: -framework CoreFoundation
#include <TargetConditionals.h>
#include <CoreFoundation/CoreFoundation.h>
static void reportUtunState(int stalled) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
        stalled ? CFSTR("io.partout.wireguard.utunStalled") : CFSTR("io.partout.wireguard.utunDrained"), NULL, NULL, true);
}
*/
import "C"

import (
	"errors"
	"os"
	"sync"
	"syscall"
	"time"

	"golang.zx2c4.com/wireguard/tun"
)

func wgCreateTun(tunFd int) (tun.Device, error) {
	dev, err := tun.CreateTUNFromFile(os.NewFile(uintptr(tunFd), "/dev/tun"), 0)
	if err != nil || C.TARGET_OS_OSX == 0 {
		return dev, err
	}
	return &queuedTun{Device: dev, sleep: time.Sleep, now: time.Now,
		stalled: func() { C.reportUtunState(1) }, drained: func() { C.reportUtunState(0) }}, nil
}

// All peers write to the same utun input queue. Keep only the caller's batch,
// never replay an accepted prefix and never block a receive worker indefinitely.
type queuedTun struct {
	tun.Device
	mu               sync.Mutex
	sleep            func(time.Duration)
	now              func() time.Time
	stalled, drained func()
	reported         bool
	first, last      time.Time
	failures         int
}

func (t *queuedTun) Write(bufs [][]byte, offset int) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	written := 0
	for delay := time.Millisecond; ; delay *= 2 {
		n, err := t.Device.Write(bufs[written:], offset)
		written += n
		full := errors.Is(err, syscall.ENOSPC)
		if n > 0 || !full {
			t.failures = 0
			if t.reported {
				t.reported = false
				t.drained()
			}
		}
		if !full || written == len(bufs) {
			return written, err
		}
		if delay > 16*time.Millisecond {
			break
		}
		t.sleep(delay)
	}
	now := t.now()
	if t.failures == 0 || now.Sub(t.last) > 2*time.Second {
		t.first, t.failures = now, 0
	}
	t.last = now
	t.failures++
	if t.failures >= 32 && now.Sub(t.first) >= 5*time.Second {
		t.failures = 0
		t.reported = true
		t.stalled()
	}
	return written, syscall.ENOSPC
}
