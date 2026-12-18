//go:build windows

package sigwatch

import (
	"os"
)

// ForwardToChild passes a caught signal on to the child. On Windows the
// console already delivers Ctrl+C and Ctrl+Break to every process attached to
// it, child included, so only the other signals (console closed, shutdown)
// need action: Windows cannot deliver them, so the child is terminated.
func ForwardToChild(pid int, sig os.Signal) {
	if pid <= 0 || sig == os.Interrupt {
		return
	}
	if p, err := os.FindProcess(pid); err == nil {
		_ = p.Kill()
	}
}
