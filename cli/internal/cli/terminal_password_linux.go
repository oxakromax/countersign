//go:build linux

package cli

import (
	"context"
	"errors"
	"io"

	"golang.org/x/sys/unix"
)

// readPasswordContext reads a line from fd with local echo disabled. It
// restores the previous terminal state as soon as ctx is canceled (for
// example on SIGINT), so echo is left enabled even if the process exits while
// a read was still blocked.
func readPasswordContext(fd int, ctx context.Context) ([]byte, error) {
	old, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		return nil, err
	}
	newState := *old
	newState.Lflag &^= unix.ECHO
	newState.Lflag |= unix.ICANON | unix.ISIG
	newState.Iflag |= unix.ICRNL
	if err := unix.IoctlSetTermios(fd, unix.TCSETS, &newState); err != nil {
		return nil, err
	}
	restored := false
	restore := func() {
		if !restored {
			restored = true
			_ = unix.IoctlSetTermios(fd, unix.TCSETS, old)
		}
	}
	defer restore()

	type result struct {
		b   []byte
		err error
	}
	ch := make(chan result, 1)
	go func() {
		b, err := readHiddenLine(fd)
		ch <- result{b: b, err: err}
	}()
	select {
	case r := <-ch:
		restore()
		return r.b, r.err
	case <-ctx.Done():
		restore()
		return nil, ctx.Err()
	}
}

func readHiddenLine(fd int) ([]byte, error) {
	var buf [1]byte
	var ret []byte
	for {
		n, err := unix.Read(fd, buf[:])
		if n > 0 {
			switch buf[0] {
			case '\b':
				if len(ret) > 0 {
					ret = ret[:len(ret)-1]
				}
			case '\n':
				return ret, nil
			case '\r':
				// ignore
			default:
				ret = append(ret, buf[0])
			}
			continue
		}
		if err != nil {
			if errors.Is(err, unix.EINTR) {
				continue
			}
			if errors.Is(err, io.EOF) && len(ret) > 0 {
				return ret, nil
			}
			return ret, err
		}
		if len(ret) > 0 {
			return ret, nil
		}
		return ret, io.EOF
	}
}
