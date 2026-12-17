// Package sigwatch centralizes SIGINT/SIGTERM handling: while waiting it
// cancels the current context, and once a child runs it forwards signals.
package sigwatch

import (
	"context"
	"os"
	"os/signal"
	"sync"
	"syscall"
)

// Watcher catches SIGINT and SIGTERM.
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
	signal.Notify(w.ch, os.Interrupt, syscall.SIGTERM)
	go w.loop()
	return w
}

func SignalProcessGroup(pid int, sig os.Signal) {
	if pid <= 0 {
		return
	}
	if s, ok := sig.(syscall.Signal); ok {
		if err := syscall.Kill(-pid, s); err == nil {
			return
		}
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
				SignalProcessGroup(pid, sig)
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

// ExitCodeForSignal returns 128+signal number for SIGINT/SIGTERM.
func ExitCodeForSignal(sig os.Signal) int {
	if s, ok := sig.(syscall.Signal); ok {
		return 128 + int(s)
	}
	return 130
}
