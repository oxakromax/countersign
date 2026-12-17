package cli

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
)

func writeExecutableScript(t *testing.T, path, body string) {
	t.Helper()
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

func TestExecutableChangedOrUnreadableBeforeExecute(t *testing.T) {
	cases := []struct {
		name   string
		change func(t *testing.T, path string)
	}{
		{"cambiado", func(t *testing.T, path string) {
			writeExecutableScript(t, path, `echo cambiado > "$1"`)
		}},
		{"ilegible", func(t *testing.T, path string) {
			if err := os.Chmod(path, 0o000); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chmod(path, 0o755) })
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fx := newFixture(t)
			dir := t.TempDir()
			cmdPath := filepath.Join(dir, "comando.sh")
			writeExecutableScript(t, cmdPath, `echo ok > "$1"`)
			witness := filepath.Join(dir, "witness")
			args := []string{"pedir", "--motivo", "huella", "--env", "TOKEN", "--", cmdPath, witness}
			done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			tc.change(t, cmdPath)
			_, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
			if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
				t.Fatal(err)
			}
			out := awaitResult(t, done, 5*time.Second)
			if out.code != ExitVerification {
				t.Fatalf("código %d, quiero %d (err=%q)", out.code, ExitVerification, out.err)
			}
			if !strings.Contains(out.err, "cambió") && !strings.Contains(out.err, "huella") {
				t.Fatalf("mensaje poco claro: %q", out.err)
			}
			if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("se ejecutó un ejecutable cambiado")
			}
			if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
				t.Fatal("solicitud no borrada")
			}
		})
	}
}

func TestExecutableUnreadableAtAskDoesNotRequest(t *testing.T) {
	fx := newFixture(t)
	dir := t.TempDir()
	cmdPath := filepath.Join(dir, "solo-ejecutable.sh")
	writeExecutableScript(t, cmdPath, `echo ok > "$1"`)
	if err := os.Chmod(cmdPath, 0o111); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(cmdPath, 0o755) })
	if _, err := os.ReadFile(cmdPath); err == nil {
		t.Skip("el usuario actual puede leer archivos sin permiso de lectura")
	}
	res := runCLI(t, []string{"pedir", "--motivo", "ilegible", "--env", "TOKEN", "--", cmdPath, "x"}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitVerification {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitVerification, res.err)
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("pidió aunque no pudo leer el ejecutable: %d", n)
	}
}

func TestRealCwdResolvesSymlinksIgnoringPWD(t *testing.T) {
	realDir := filepath.Join(t.TempDir(), "real")
	if err := os.Mkdir(realDir, 0o700); err != nil {
		t.Fatal(err)
	}
	linkDir := filepath.Join(t.TempDir(), "enlace")
	if err := os.Symlink(realDir, linkDir); err != nil {
		t.Fatal(err)
	}
	t.Chdir(linkDir)
	t.Setenv("PWD", filepath.Join(t.TempDir(), "falsa"))
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "cwd", "--env", "TOKEN", "--", "sh", "-c", `pwd -P > "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
	want, _ := filepath.EvalSymlinks(realDir)
	if req.Cwd != want {
		t.Fatalf("Cwd=%q, quiero %q", req.Cwd, want)
	}
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	assertFileContent(t, witness, []byte(want+"\n"))
}

func TestNonUTF8RejectedBeforeRequest(t *testing.T) {
	bad := string([]byte{'x', 0xff})
	badDir := filepath.Join(t.TempDir(), "carpeta-"+string([]byte{0xff}))
	if err := os.Mkdir(badDir, 0o700); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name  string
		args  []string
		chdir string
	}{
		{"motivo", []string{"pedir", "--motivo", bad, "--env", "TOKEN", "--", "sh", "-c", "true"}, ""},
		{"argumento", []string{"pedir", "--motivo", "ok", "--env", "TOKEN", "--", "sh", "-c", "true", bad}, ""},
		{"etiqueta", []string{"pedir", "--motivo", "ok", "--env", "TOKEN", "--etiqueta", "TOKEN=" + bad, "--", "sh", "-c", "true"}, ""},
		{"carpeta", []string{"pedir", "--motivo", "ok", "--env", "TOKEN", "--", "sh", "-c", "true"}, badDir},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if tc.chdir != "" {
				t.Chdir(tc.chdir)
			}
			fx := newFixture(t)
			res := runCLI(t, tc.args, &mockTerminal{}, defaultTestDeps())
			if res.code != ExitUsage {
				t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitUsage, res.err)
			}
			if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
				t.Fatalf("creó solicitud con UTF-8 inválido: %d", n)
			}
		})
	}
}

func TestCleanupRegisteredBeforePOST(t *testing.T) {
	t.Run("conexion_cortada", func(t *testing.T) {
		fx := newFixture(t)
		witness := filepath.Join(t.TempDir(), "witness")
		var mu sync.Mutex
		var postID, deletePath string
		fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
			if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/requests") {
				raw, _ := io.ReadAll(r.Body)
				var env protocol.Envelope
				_ = json.Unmarshal(raw, &env)
				mu.Lock()
				postID = env.ID
				mu.Unlock()
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte(`{"error":"busy"}`))
				return true
			}
			if r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/requests/") {
				mu.Lock()
				deletePath = r.URL.Path
				mu.Unlock()
				w.WriteHeader(http.StatusNoContent)
				return true
			}
			return false
		})
		args := []string{"pedir", "--motivo", "limpieza", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitNetwork {
			t.Fatalf("código %d, quiero %d", out.code, ExitNetwork)
		}
		mu.Lock()
		id, del := postID, deletePath
		mu.Unlock()
		if id == "" || !strings.HasSuffix(del, "/requests/"+id) {
			t.Fatalf("no borró la solicitud tras fallar el POST: id=%q delete=%q", id, del)
		}
	})

	t.Run("ctrl_c", func(t *testing.T) {
		fx := newFixture(t)
		witness := filepath.Join(t.TempDir(), "witness")
		started := make(chan struct{}, 1)
		release := make(chan struct{})
		t.Cleanup(func() { close(release) })
		var mu sync.Mutex
		deleted := false
		fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
			if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/requests") {
				select {
				case started <- struct{}{}:
				default:
				}
				select {
				case <-r.Context().Done():
				case <-release:
				}
				return true
			}
			if r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/requests/") {
				mu.Lock()
				deleted = true
				mu.Unlock()
				w.WriteHeader(http.StatusNoContent)
				return true
			}
			return false
		})
		args := []string{"pedir", "--motivo", "limpieza senal", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatal("no llegó el POST")
		}
		if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 3*time.Second)
		if out.code != 128+int(syscall.SIGINT) {
			t.Fatalf("código %d, quiero %d", out.code, 128+int(syscall.SIGINT))
		}
		mu.Lock()
		wasDeleted := deleted
		mu.Unlock()
		if !wasDeleted {
			t.Fatal("no intentó borrar la solicitud tras Ctrl+C")
		}
		if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("el comando se ejecutó")
		}
	})
}

func TestDesemparejarSoloLocal(t *testing.T) {
	fx := newFixture(t)
	cfg := fx.cfg
	cfg.URL = "http://127.0.0.1:1"
	if err := config.SaveConfig(cfg); err != nil {
		t.Fatal(err)
	}
	res := runCLI(t, []string{"desemparejar"}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitNetwork {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitNetwork, res.err)
	}
	if !strings.Contains(res.err, "--solo-local") {
		t.Fatalf("el error no menciona --solo-local: %q", res.err)
	}
	if _, err := config.LoadConfig(); err != nil {
		t.Fatalf("perdió la configuración antes de --solo-local: %v", err)
	}
	res = runCLI(t, []string{"desemparejar", "--solo-local"}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitOK {
		t.Fatalf("--solo-local: código %d, err=%q", res.code, res.err)
	}
	if !strings.Contains(res.err, "buzón remoto puede seguir vivo") {
		t.Fatalf("no avisó del buzón remoto: %q", res.err)
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("config tras --solo-local: %v", err)
	}
	if !fx.fake.MailboxExists(fx.mailbox) {
		t.Fatal("el buzón remoto se tocó con --solo-local")
	}
}

func TestEstadoDoesNotPrintUnsafeNames(t *testing.T) {
	fx := newFixture(t)
	cfg := fx.cfg
	cfg.PhoneName = "celular\x1b[31m\nmalo"
	cfg.PCName = "pc\x1b[2J"
	if err := config.SaveConfig(cfg); err != nil {
		t.Fatal(err)
	}
	res := runCLI(t, []string{"estado"}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if strings.Contains(res.out, "\x1b") || strings.Contains(res.out, "celular") || strings.Contains(res.out, "pc\x1b") {
		t.Fatalf("estado imprimió un nombre sin validar: %q", res.out)
	}
	if !strings.Contains(res.out, "(nombre inválido)") {
		t.Fatalf("estado no indicó nombre inválido: %q", res.out)
	}
}

func TestTrimmedSecretRedactedInChildOutput(t *testing.T) {
	fx := newFixture(t)
	script := `printf '%s' "$TOKEN" | tr -d '[:space:]'`
	args := []string{"pedir", "--motivo", "recorte", "--env", "TOKEN", "--", "sh", "-c", script}
	res, _, _ := runApproved(t, fx, args, []byte("  secreto-trim-123  "))
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if res.out != "[oculto]" {
		t.Fatalf("no ocultó la versión recortada: %q", res.out)
	}
	assertNoSecret(t, "stdout", res.out, []byte("secreto-trim-123"))
}
