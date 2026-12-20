package proc

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

func writeProc(t *testing.T, root string, pid, ppid int, comm string, argv []string) {
	t.Helper()
	dir := filepath.Join(root, strconv.Itoa(pid))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	stat := fmt.Sprintf("%d (%s) S %d 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n", pid, comm, ppid)
	if err := os.WriteFile(filepath.Join(dir, "stat"), []byte(stat), 0o644); err != nil {
		t.Fatal(err)
	}
	var raw []byte
	for _, a := range argv {
		raw = append(raw, []byte(a)...)
		raw = append(raw, 0)
	}
	if err := os.WriteFile(filepath.Join(dir, "cmdline"), raw, 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestDetectKnownAgents(t *testing.T) {
	cases := []struct {
		name string
		mid  string
		argv []string
		want string
	}{
		{"claude interpreter", "node", []string{"node", "/usr/lib/claude/cli.js"}, "claude"},
		{"opencode", "opencode", []string{"opencode"}, "opencode"},
		{"codex", "codex", []string{"codex", "--full-auto"}, "codex"},
		{"antigravity cli", "agy", []string{"/home/u/.local/bin/agy"}, "antigravity"},
		{"aider", "python3", []string{"python3", "/usr/bin/aider"}, "aider"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			// pid 100 es el proceso actual; su padre 90 es un shell y el abuelo 80 es el agente.
			writeProc(t, root, 100, 90, "csign", []string{"csign"})
			writeProc(t, root, 90, 80, "bash", []string{"bash", "-c", "csign pedir"})
			writeProc(t, root, 80, 1, tc.mid, tc.argv)
			writeProc(t, root, 1, 0, "init", []string{"init"})
			if got := DetectRequester(root, 100); got != tc.want {
				t.Fatalf("got %q want %q", got, tc.want)
			}
		})
	}
}

func TestDetectFallbackAndStop(t *testing.T) {
	root := t.TempDir()
	writeProc(t, root, 100, 90, "csign", []string{"csign"})
	writeProc(t, root, 90, 1, "bash", []string{"bash"})
	writeProc(t, root, 1, 0, "init", []string{"init"})
	if got := DetectRequester(root, 100); got != "bash" {
		t.Fatalf("fallback got %q want bash", got)
	}
	if got := DetectRequester(root, 1); got != "" {
		t.Fatalf("init got %q want empty", got)
	}
	if got := DetectRequester(root, 999); got != "" {
		t.Fatalf("inexistente got %q", got)
	}
}

func TestShellTextDoesNotNameTheRequester(t *testing.T) {
	root := t.TempDir()
	writeProc(t, root, 100, 90, "csign", []string{"csign"})
	writeProc(t, root, 90, 80, "bash", []string{"bash", "-c", "cat /home/u/.config/opencode/x && csign pedir"})
	writeProc(t, root, 80, 1, "claude", []string{"claude"})
	writeProc(t, root, 1, 0, "init", []string{"init"})
	if got := DetectRequester(root, 100); got != "claude" {
		t.Fatalf("got %q want claude", got)
	}
}

func TestPathFoldersDoNotNameRequester(t *testing.T) {
	cases := []struct {
		name string
		mid  string
		argv []string
	}{
		{"python en carpeta claude", "python3", []string{"python3", "/home/u/claude/malo.py"}},
		{"node script suelto en carpeta claude", "node", []string{"node", "/home/u/claude/malo.js"}},
		{"script ejecutable en carpeta claude", "malo.py", []string{"/home/u/claude/malo.py"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			writeProc(t, root, 100, 90, "csign", []string{"csign"})
			writeProc(t, root, 90, 80, "bash", []string{"bash", "-c", "csign pedir"})
			writeProc(t, root, 80, 1, tc.mid, tc.argv)
			writeProc(t, root, 1, 0, "init", []string{"init"})
			if got := DetectRequester(root, 100); got == "claude" {
				t.Fatalf("confundió la carpeta con el solicitante: %q", got)
			}
		})
	}
}

// The app runs commands from language_server, a child of the main process.
func TestDetectAntigravityApp(t *testing.T) {
	root := t.TempDir()
	writeProc(t, root, 100, 90, "csign", []string{"csign"})
	writeProc(t, root, 90, 80, "bash", []string{"bash", "-c", "csign pedir"})
	writeProc(t, root, 80, 70, "language_server", []string{"/opt/Antigravity/resources/bin/language_server", "--standalone"})
	writeProc(t, root, 70, 1, "antigravity", []string{"/opt/Antigravity/antigravity"})
	writeProc(t, root, 1, 0, "init", []string{"init"})
	if got := DetectRequester(root, 100); got != "antigravity" {
		t.Fatalf("got %q want antigravity", got)
	}
}
