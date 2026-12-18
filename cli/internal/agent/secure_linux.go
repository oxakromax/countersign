//go:build linux

package agent

import "golang.org/x/sys/unix"

// protectBuffer tries to keep a secret buffer out of swap and core dumps. It is
// best effort: failure is ignored.
func protectBuffer(b []byte) {
	if len(b) == 0 {
		return
	}
	_ = unix.Mlock(b)
	_ = unix.Madvise(b, unix.MADV_DONTDUMP)
}

// releaseBuffer undoes protectBuffer (also best effort) before zeroing.
func releaseBuffer(b []byte) {
	if len(b) == 0 {
		return
	}
	_ = unix.Munlock(b)
}

func zeroBytes(b []byte) {
	for i := range b {
		b[i] = 0
	}
}
