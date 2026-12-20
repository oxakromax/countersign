//go:build windows

package cli

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestWindowsChild hace de comando aprobado: anota lo que recibió.
func TestWindowsChild(t *testing.T) {
	out := os.Getenv("CSIGN_TEST_OUT")
	if out == "" {
		t.Skip("solo corre como hijo de csign")
	}
	report := os.Getenv("TOKEN") + "\n" + os.Getenv("Path") + "\n" + os.Getenv("NODE_OPTIONS")
	if err := os.WriteFile(out, []byte(report), 0o600); err != nil {
		t.Fatal(err)
	}
	os.Stdout.WriteString("valor: " + os.Getenv("TOKEN") + "\n")
	os.Exit(7)
}

func TestPedirOnWindows(t *testing.T) {
	fx := newFixture(t)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(t.TempDir(), "hijo.txt")
	t.Setenv("CSIGN_TEST_OUT", out)
	t.Setenv("token", "heredado")
	t.Setenv("NODE_OPTIONS", "--require malo")
	path := os.Getenv("Path")
	secret := "SECRETO-falso-ñ-12345"
	res, req, _ := runApproved(t, fx, []string{"pedir", "--motivo", "windows", "--env", "TOKEN", "--",
		exe, "-test.run=^TestWindowsChild$"}, []byte(secret))
	if res.code != 7 {
		t.Fatalf("código %d, quiero 7: %s", res.code, res.err)
	}
	if strings.Contains(res.out, secret) || !strings.Contains(res.out, "valor: ") {
		t.Fatalf("salida sin ocultar el secreto: %q", res.out)
	}
	assertFileContent(t, out, []byte(secret+"\n"+path+"\n"))
	if req.Command[0] != exe {
		t.Fatalf("comando %q", req.Command)
	}
}

func TestBatchArgumentsAreRejectedBeforeAsking(t *testing.T) {
	fx := newFixture(t)
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "npm.cmd"), []byte("@exit /b 5\r\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("Path", dir+";"+os.Getenv("Path"))
	res := runCLI(t, []string{"aprobar", "--motivo", "x", "--", "npm", "run", `a"&calc.exe`}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitUsage || !strings.Contains(res.err, "cmd.exe") {
		t.Fatalf("código %d: %q", res.code, res.err)
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se pidió %d veces", n)
	}
	res, req, _ := runApproved(t, fx, []string{"aprobar", "--motivo", "x", "--", "npm", "run", "build"}, nil)
	if res.code != 5 || !strings.EqualFold(filepath.Base(req.Command[0]), "npm.cmd") {
		t.Fatalf("código %d, comando %q: %s", res.code, req.Command, res.err)
	}
}

func TestSameVariableWithOtherCaseIsRejected(t *testing.T) {
	newFixture(t)
	res := runCLI(t, []string{"pedir", "--motivo", "x", "--env", "TOKEN", "--texto", "Token", "--", "cmd"}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitUsage {
		t.Fatalf("código %d: %q", res.code, res.err)
	}
}
