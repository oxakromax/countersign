//go:build linux

// Package hardening reduces the chance of the CLI process being dumped to disk.
package hardening

import "syscall"

const prSetDumpable = 4

// Harden disables core dumps and marks the process non-dumpable.
func Harden() {
	_ = syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{Cur: 0, Max: 0})
	_, _, _ = syscall.RawSyscall6(syscall.SYS_PRCTL, prSetDumpable, 0, 0, 0, 0, 0)
}
