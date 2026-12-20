//go:build linux

package hardening

import (
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
)

func TestHardenHelper(t *testing.T) {
	if os.Getenv("CSIGN_HARDEN_HELPER") != "1" {
		return
	}
	Harden()
	var rl syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_CORE, &rl); err != nil {
		os.Exit(3)
	}
	r1, _, errno := syscall.RawSyscall6(syscall.SYS_PRCTL, 3 /* PR_GET_DUMPABLE */, 0, 0, 0, 0, 0)
	if errno != 0 {
		os.Exit(4)
	}
	os.Stdout.WriteString("core=" + itoa(rl.Cur) + " max=" + itoa(rl.Max) + " dumpable=" + itoa(uint64(r1)) + "\n")
	os.Exit(0)
}

func itoa(v uint64) string {
	if v == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for v > 0 {
		i--
		b[i] = byte('0' + v%10)
		v /= 10
	}
	return string(b[i:])
}

func TestHardenDisablesDumps(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestHardenHelper$")
	cmd.Env = append(os.Environ(), "CSIGN_HARDEN_HELPER=1")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("helper: %v: %s", err, out)
	}
	if strings.TrimSpace(string(out)) != "core=1 max=1 dumpable=0" {
		t.Fatalf("endurecimiento inesperado: %q", out)
	}
}
