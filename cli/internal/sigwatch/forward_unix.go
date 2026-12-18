//go:build unix

package sigwatch

import (
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

// hasForegroundTerminal reports whether this process has a controlling
// terminal and its process group is the terminal's foreground group.
func hasForegroundTerminal() bool {
	fd, err := unix.Open("/dev/tty", unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	fg, err := unix.IoctlGetInt(fd, unix.TIOCGPGRP)
	if err != nil {
		return false
	}
	return fg == unix.Getpgrp()
}

// ForwardToChild sends sig to the child process once, except SIGINT when the
// terminal already delivered it to our foreground process group (the child
// shares our process group).
func ForwardToChild(pid int, sig os.Signal) {
	if pid <= 0 {
		return
	}
	if s, ok := sig.(syscall.Signal); ok {
		if s == syscall.SIGINT && hasForegroundTerminal() {
			return
		}
		_ = syscall.Kill(pid, s)
		return
	}
	if p, err := os.FindProcess(pid); err == nil {
		_ = p.Signal(sig)
	}
}
