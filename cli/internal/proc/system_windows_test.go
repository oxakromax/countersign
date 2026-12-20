package proc

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestDetectRequesterOnThisPC(t *testing.T) {
	if os.Getenv("CSIGN_TEST_CHILD") != "" {
		os.Stdout.WriteString("[" + DetectRequester("", os.Getpid()) + "]")
		os.Exit(0)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestDetectRequesterOnThisPC$")
	cmd.Env = append(os.Environ(), "CSIGN_TEST_CHILD=1")
	out, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	// "go test" names this binary proc.test.exe.
	if string(out) != "["+strings.TrimSuffix(strings.ToLower(filepath.Base(exe)), ".exe")+"]" {
		t.Fatalf("solicitante %s", out)
	}
}

func TestReusedParentNumberIsIgnored(t *testing.T) {
	procs := map[int]procInfo{
		100: {comm: "csign", ppid: 90, started: 1000},
		90:  {comm: "claude", ppid: 1, started: 2000},
	}
	read := func(pid int) (procInfo, bool) { p, ok := procs[pid]; return p, ok }
	if got := detect(read, 100); got != "" {
		t.Fatalf("nombró a un proceso más nuevo: %q", got)
	}
	procs[90] = procInfo{comm: "claude", ppid: 1, started: 500}
	if got := detect(read, 100); got != "claude" {
		t.Fatalf("got %q, quiero claude", got)
	}
}
