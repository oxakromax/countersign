//go:build unix

package agent

import (
	"os/exec"
	"syscall"
)

// ownProcessGroup runs cmd in its own process group and, on cancel, kills the
// whole group so no helper outlives the dialog.
func ownProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		}
		return nil
	}
}
