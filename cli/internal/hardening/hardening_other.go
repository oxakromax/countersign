//go:build !linux

package hardening

// Harden is a no-op on platforms without Linux prctl/rlimit semantics.
func Harden() {}
