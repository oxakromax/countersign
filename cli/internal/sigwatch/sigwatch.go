// Package sigwatch centralizes SIGINT/SIGTERM/SIGHUP handling: while waiting
// it cancels the current context, and once a child runs it forwards signals
// without duplicating terminal-delivered Ctrl+C.
package sigwatch

import (
	"context"
	"os"
	"os/signal"
	"sync"
	"syscall"

	"golang.org/x/sys/unix"
)

// Watcher catches SIGINT, SIGTERM and SIGHUP.
type Watcher struct {
	ch     chan os.Signal
	done   chan struct{}
	cancel context.CancelFunc

	mu      sync.Mutex
	pending os.Signal
	child   *os.Process
	stopped bool
}

// New starts watching signals. cancel is called on the first signal received
// while no child is attached.
func New(cancel context.CancelFunc) *Watcher {
	w := &Watcher{
		ch:     make(chan os.Signal, 4),
		done:   make(chan struct{}),
		cancel: cancel,
	}
	signal.Notify(w.ch, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	go w.loop()
	return w
}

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

func (w *Watcher) loop() {
	for {
		select {
		case sig := <-w.ch:
			w.mu.Lock()
			if w.stopped {
				w.mu.Unlock()
				return
			}
			if w.child != nil {
				pid := w.child.Pid
				w.mu.Unlock()
				ForwardToChild(pid, sig)
				continue
			}
			if w.pending == nil {
				w.pending = sig
				if w.cancel != nil {
					w.cancel()
				}
			}
			w.mu.Unlock()
		case <-w.done:
			return
		}
	}
}

// Pending returns the signal that interrupted the wait, if any.
func (w *Watcher) Pending() os.Signal {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.pending
}

// AttachChild binds the running child. It returns any signal that arrived
// while starting the child, and clears it so the caller can forward it.
func (w *Watcher) AttachChild(p *os.Process) os.Signal {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.child = p
	sig := w.pending
	w.pending = nil
	return sig
}

// DetachChild unbinds the child after it exits.
func (w *Watcher) DetachChild() {
	w.mu.Lock()
	w.child = nil
	w.mu.Unlock()
}

// Stop stops signal delivery and the watcher goroutine.
func (w *Watcher) Stop() {
	signal.Stop(w.ch)
	w.mu.Lock()
	if w.stopped {
		w.mu.Unlock()
		return
	}
	w.stopped = true
	w.mu.Unlock()
	close(w.done)
}

// ExitCodeForSignal returns 128+signal number for caught signals.
func ExitCodeForSignal(sig os.Signal) int {
	if s, ok := sig.(syscall.Signal); ok {
		return 128 + int(s)
	}
	return 130
}
