//go:build linux

// Package hardening reduces the chance of the CLI process being dumped to disk.
package hardening

import "syscall"

const prSetDumpable = 4

// coreLimit is 1, not 0, on purpose. When core_pattern pipes to a handler such
// as systemd-coredump, the kernel ignores a limit of 0 and the handler stores
// the whole environment, including the secrets handed to the command. A limit
// of 1 is the value the kernel treats as "do not run the handler", and it is
// also too small for a core file. The child inherits it and cannot raise it.
const coreLimit = 1

// Harden disables core dumps, for this process and for the approved command,
// and marks this process non-dumpable.
func Harden() {
	_ = syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{Cur: coreLimit, Max: coreLimit})
	_, _, _ = syscall.RawSyscall6(syscall.SYS_PRCTL, prSetDumpable, 0, 0, 0, 0, 0)
}
