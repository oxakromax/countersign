//go:build windows

package agent

import (
	"os/exec"
	"syscall"
)

// ownProcessGroup runs cmd in its own process group and kills it on cancel.
func ownProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: syscall.CREATE_NEW_PROCESS_GROUP}
	cmd.Cancel = func() error {
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		return nil
	}
}
