package cli

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

func resolvedPath(t *testing.T, name string) string {
	t.Helper()
	p, err := exec.LookPath(name)
	if err != nil {
		t.Fatal(err)
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		t.Fatal(err)
	}
	return abs
}

func runApproved(t *testing.T, fx *testFixture, args []string, secret []byte) (cliResult, protocol.Request, protocol.Envelope) {
	t.Helper()
	deps := defaultTestDeps()
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, res := approvePending(t, fx, env, secret)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	resCLI := awaitResult(t, done, 5*time.Second)
	return resCLI, req, env
}

func assertNoSecretOnDisk(t *testing.T, home string, secret []byte) {
	t.Helper()
	err := filepath.Walk(home, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return err
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if len(secret) > 0 && strings.Contains(string(raw), string(secret)) {
			t.Fatalf("secreto encontrado en disco en %s", path)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestPedirSecretEnvRedactionAndRequestFields(t *testing.T) {
	fx := newFixture(t)
	deps := defaultTestDeps()
	deps.ProcRoot = fakeProcWithAgent(t, "claude")
	witness := filepath.Join(t.TempDir(), "witness")
	secret := "SECRETO-falso-ñ-12345"
	script := `printf '%s' "$TOKEN" > "$1"; printf '%s' "$TOKEN"; printf '%s' "$TOKEN" >&2`
	args := []string{"pedir", "--motivo", "publicar el paquete", "--env", "TOKEN", "--", "sh", "-c", script, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, hash := openPending(t, fx, env)
	if req.Kind != protocol.KindSecret || req.Label != "TOKEN" || req.Reason != "publicar el paquete" {
		t.Fatalf("request inesperado: %+v", req)
	}
	wantCmd := []string{resolvedPath(t, "sh"), "-c", script, "sh", witness}
	if len(req.Command) != len(wantCmd) {
		t.Fatalf("command %v, quiero %v", req.Command, wantCmd)
	}
	for i := range wantCmd {
		if req.Command[i] != wantCmd[i] {
			t.Fatalf("command[%d]=%q, quiero %q", i, req.Command[i], wantCmd[i])
		}
	}
	cwd, _ := os.Getwd()
	host, _ := os.Hostname()
	if req.Cwd != cwd || req.Host != host || req.Requester != "claude" {
		t.Fatalf("metadatos inesperados: cwd=%q host=%q requester=%q", req.Cwd, req.Host, req.Requester)
	}
	if req.ExpiresAt-req.CreatedAt != 300 || req.EphPub == "" || req.ID == "" {
		t.Fatalf("campos de solicitud inesperados: %+v", req)
	}
	res, err := fx.phone.Approve(req, hash, []byte(secret), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	assertFileContent(t, witness, []byte(secret))
	if !strings.Contains(out.out, "[oculto]") || !strings.Contains(out.err, "[oculto]") {
		t.Fatalf("no ocultó: out=%q err=%q", out.out, out.err)
	}
	assertNoSecret(t, "stdout", out.out, []byte(secret))
	assertNoSecret(t, "stderr", out.err, []byte(secret))
	assertNoSecretOnDisk(t, fx.home, []byte(secret))
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("la solicitud no se confirmó/borró en el Worker")
	}
}

func TestPedirSecretStdinMultiline(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	secret := []byte("primera-linea-123\nsegunda-linea-456")
	script := `cat > "$1"; sed -n '1p' "$1"; sed -n '2p' "$1"`
	args := []string{"pedir", "--motivo", "leer por stdin", "--stdin", "--", "sh", "-c", script, "sh", witness}
	res, req, env := runApproved(t, fx, args, secret)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if req.Label != "stdin" || req.Kind != protocol.KindSecret {
		t.Fatalf("label inesperado: %+v", req)
	}
	assertFileContent(t, witness, secret)
	if strings.Count(res.out, "[oculto]") < 2 {
		t.Fatalf("no ocultó cada línea: %q", res.out)
	}
	assertNoSecret(t, "stdout", res.out, secret)
	assertNoSecret(t, "stdout línea 1", res.out, []byte("primera-linea-123"))
	assertNoSecret(t, "stdout línea 2", res.out, []byte("segunda-linea-456"))
	assertNoSecret(t, "stderr", res.err, secret)
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestAprobarKindApproval(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	script := `echo ok > "$1"`
	args := []string{"aprobar", "--motivo", "desplegar", "--", "sh", "-c", script, "sh", witness}
	res, req, env := runApproved(t, fx, args, nil)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if req.Kind != protocol.KindApproval || req.Label != "" || req.EphPub != "" {
		t.Fatalf("solicitud de aprobación inesperada: %+v", req)
	}
	if req.Reason != "desplegar" || req.Command[0] != resolvedPath(t, "sh") {
		t.Fatalf("metadatos inesperados: %+v", req)
	}
	assertFileContent(t, witness, []byte("ok\n"))
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestPedirDenied(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "no aprobar", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := denyPending(t, fx, env)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied {
		t.Fatalf("código %d, quiero %d", out.code, ExitDenied)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó tras rechazo")
	}
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada tras rechazo")
	}
}

func TestPedirExpiredServer410(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	var once sync.Once
	fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/response") {
			once.Do(func() { fx.fake.Advance(2 * time.Hour) })
		}
		return false
	})
	args := []string{"pedir", "--motivo", "vencer", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitExpired {
		t.Fatalf("código %d, quiero %d", out.code, ExitExpired)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó tras vencer")
	}
}

func TestPedirExpiredLocalClock(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	deps := defaultTestDeps()
	var advanced atomic.Bool
	deps.Now = func() time.Time {
		if advanced.Load() {
			return time.Now().Add(2 * time.Hour)
		}
		return time.Now()
	}
	args := []string{"pedir", "--motivo", "vencer local", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approvePending(t, fx, env, []byte("secreto-falso-123"))
	advanced.Store(true)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitExpired {
		t.Fatalf("código %d, quiero %d", out.code, ExitExpired)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó con reloj vencido")
	}
}

func TestPedirAlteredResponse(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	secret := []byte("secreto-alterado-123")
	args := []string{"pedir", "--motivo", "alterar", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, hash := openPending(t, fx, env)
	res, err := fx.phone.Approve(req, hash, secret, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	res.Body = protocol.B64([]byte(`{"v":1,"id":"alterado"}`))
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitVerification {
		t.Fatalf("código %d, quiero %d", out.code, ExitVerification)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó con respuesta alterada")
	}
	assertNoSecret(t, "stdout", out.out, secret)
	assertNoSecret(t, "stderr", out.err, secret)
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestPedirRepeatedResponse(t *testing.T) {
	fx := newFixture(t)
	// Primera solicitud legítima para obtener una respuesta válida.
	witness1 := filepath.Join(t.TempDir(), "witness1")
	secret1 := []byte("secreto-primero-123")
	args1 := []string{"pedir", "--motivo", "primera", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness1}
	done1, _, _ := startCLI(t, args1, &mockTerminal{}, defaultTestDeps())
	env1, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req1, hash1 := openPending(t, fx, env1)
	res1, err := fx.phone.Approve(req1, hash1, secret1, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env1.ID, res1); err != nil {
		t.Fatal(err)
	}
	out1 := awaitResult(t, done1, 5*time.Second)
	if out1.code != ExitOK {
		t.Fatalf("primera solicitud: %d %q", out1.code, out1.err)
	}
	// Segunda solicitud: el Worker devuelve la respuesta de la primera.
	witness2 := filepath.Join(t.TempDir(), "witness2")
	args2 := []string{"pedir", "--motivo", "segunda", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness2}
	done2, _, _ := startCLI(t, args2, &mockTerminal{}, defaultTestDeps())
	env2, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if env2.ID == env1.ID {
		t.Fatal("misma solicitud reutilizada")
	}
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env2.ID, res1); err != nil {
		t.Fatal(err)
	}
	out2 := awaitResult(t, done2, 5*time.Second)
	if out2.code != ExitVerification {
		t.Fatalf("repetida: código %d, quiero %d", out2.code, ExitVerification)
	}
	if _, err := os.Stat(witness2); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó con respuesta repetida")
	}
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env2.ID, 2*time.Second) {
		t.Fatal("solicitud repetida no borrada")
	}
}

func TestPedirOtherPhoneSignature(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	secret := []byte("secreto-otro-celular-1")
	args := []string{"pedir", "--motivo", "otro celular", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, hash := openPending(t, fx, env)
	otherKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	attacker := protocol.SimulatedPhone{Key: otherKey, Keys: fx.phone.Keys, Mailbox: fx.mailbox}
	res, err := attacker.Approve(req, hash, secret, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitVerification {
		t.Fatalf("código %d, quiero %d", out.code, ExitVerification)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó con firma de otro celular")
	}
	assertNoSecret(t, "stdout", out.out, secret)
	assertNoSecret(t, "stderr", out.err, secret)
}

func TestRedirectsNotFollowed(t *testing.T) {
	for _, method := range []string{http.MethodPost, http.MethodGet} {
		t.Run(method, func(t *testing.T) {
			fx := newFixture(t)
			var hits atomic.Int32
			target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				hits.Add(1)
				w.WriteHeader(http.StatusOK)
			}))
			defer target.Close()
			fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
				if r.Method != method {
					return false
				}
				if method == http.MethodGet && !strings.HasSuffix(r.URL.Path, "/response") {
					return false
				}
				http.Redirect(w, r, target.URL+"/destino", http.StatusFound)
				return true
			})
			witness := filepath.Join(t.TempDir(), "witness")
			args := []string{"pedir", "--motivo", "redirigir", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
			done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
			out := awaitResult(t, done, 5*time.Second)
			if out.code != ExitNetwork {
				t.Fatalf("código %d, quiero %d", out.code, ExitNetwork)
			}
			if hits.Load() != 0 {
				t.Fatal("siguió la redirección")
			}
			if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("el comando se ejecutó tras redirección")
			}
			if method == http.MethodPost {
				if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 1 {
					t.Fatalf("POST reintentado: %d", n)
				}
			}
		})
	}
}

func TestServerErrorOnPostNotRetried(t *testing.T) {
	fx := newFixture(t)
	fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/requests") {
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":"busy"}`))
			return true
		}
		return false
	})
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "fallo", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitNetwork {
		t.Fatalf("código %d, quiero %d", out.code, ExitNetwork)
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 1 {
		t.Fatalf("POST reintentado: %d", n)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó tras error del servidor")
	}
}

func TestNULSecretViaEnvRejected(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	secret := []byte("NULsecreto\x00falso-123")
	args := []string{"pedir", "--motivo", "nul", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approvePending(t, fx, env, secret)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitVerification {
		t.Fatalf("código %d, quiero %d", out.code, ExitVerification)
	}
	if !strings.Contains(out.err, "NUL") {
		t.Fatalf("error sin mención de NUL: %q", out.err)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó con secreto NUL")
	}
	if strings.Contains(out.out+out.err, "NULsecreto") || strings.Contains(out.out+out.err, "falso-123") {
		t.Fatal("fragmento del secreto apareció en la salida")
	}
}

func TestShortSecretWarnsAndDoesNotHide(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	secret := []byte("abc")
	script := `printf '%s' "$TOKEN" > "$1"; printf '%s' "$TOKEN"`
	args := []string{"pedir", "--motivo", "corto", "--env", "TOKEN", "--", "sh", "-c", script, "sh", witness}
	res, _, _ := runApproved(t, fx, args, secret)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	assertFileContent(t, witness, secret)
	if !strings.Contains(res.out, "abc") {
		t.Fatalf("ocultó un secreto de menos de 4: %q", res.out)
	}
	if strings.Contains(res.out, "[oculto]") {
		t.Fatalf("ocultó un secreto de menos de 4: %q", res.out)
	}
	if !strings.Contains(res.err, "menos de 4") {
		t.Fatalf("no avisó por stderr: %q", res.err)
	}
	if strings.Contains(res.err, "abc") {
		t.Fatalf("el aviso incluyó el secreto: %q", res.err)
	}
}

func TestDangerousEnvNamesRejected(t *testing.T) {
	fx := newFixture(t)
	names := []string{
		"PATH", "LD_PRELOAD", "LD_LIBRARY_PATH", "DYLD_INSERT_LIBRARIES", "BASH_ENV",
		"ENV", "IFS", "NODE_OPTIONS", "PYTHONPATH", "PYTHONHOME", "GIT_SSH_COMMAND",
		"BASH_FUNC_x%%", "1MAL", "MAL-NOMBRE", "A=B", "", "path", "python_token",
	}
	for _, name := range names {
		witness := filepath.Join(t.TempDir(), "witness")
		args := []string{"pedir", "--motivo", "peligroso", "--env", name, "--", "sh", "-c", `touch "$1"`, "sh", witness}
		res := runCLI(t, args, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUsage {
			t.Errorf("env %q: código %d, quiero %d (err=%q)", name, res.code, ExitUsage, res.err)
		}
		if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("env %q: ejecutó el comando", name)
		}
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se enviaron %d solicitudes con entornos peligrosos", n)
	}
}

func TestUsageErrors(t *testing.T) {
	fx := newFixture(t)
	cases := [][]string{
		{},
		{"desconocido"},
		{"pedir", "--env", "TOKEN", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--stdin", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--vence", "10s", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--vence", "16m", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--desconocida", "--", "sh", "-c", "true"},
		{"aprobar", "--motivo", "x", "--env", "TOKEN", "--", "sh", "-c", "true"},
		{"estado", "extra"},
		{"desemparejar", "extra"},
		{"emparejar"},
		{"emparejar", "--url", "http://ejemplo.example"},
	}
	for i, args := range cases {
		res := runCLI(t, args, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUsage {
			t.Errorf("caso %d %v: código %d, quiero %d (err=%q)", i, args, res.code, ExitUsage, res.err)
		}
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se enviaron solicitudes en errores de uso: %d", n)
	}
}

func TestCommandNotFoundBeforeAsking(t *testing.T) {
	fx := newFixture(t)
	res := runCLI(t, []string{"pedir", "--motivo", "x", "--env", "TOKEN", "--", "comando-inexistente-xyz"}, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitUsage {
		t.Fatalf("código %d, quiero %d", res.code, ExitUsage)
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("pidió antes de resolver el comando: %d", n)
	}
}

func TestKeyringUnavailableWithExistingConfig(t *testing.T) {
	fx := newFixture(t)
	keyring.MockInitWithError(errors.New("sin llavero"))
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "sin llavero", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	res := runCLI(t, args, &mockTerminal{}, defaultTestDeps())
	if res.code != ExitUnpaired {
		t.Fatalf("código %d, quiero %d", res.code, ExitUnpaired)
	}
	if !strings.Contains(res.err, "llavero") {
		t.Fatalf("error sin mención del llavero: %q", res.err)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó sin llavero")
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se pidió con llavero ausente: %d", n)
	}
	estado := runCLI(t, []string{"estado"}, &mockTerminal{}, defaultTestDeps())
	if estado.code != ExitUnpaired {
		t.Fatalf("estado sin llavero: %d", estado.code)
	}
}

func TestEstadoYDesemparejar(t *testing.T) {
	t.Run("sin_emparejar", func(t *testing.T) {
		keyring.MockInit()
		t.Setenv("HOME", t.TempDir())
		res := runCLI(t, []string{"estado"}, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUnpaired || !strings.Contains(res.out, "Sin emparejar") {
			t.Fatalf("estado: %d %q", res.code, res.out)
		}
		res = runCLI(t, []string{"desemparejar"}, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUnpaired {
			t.Fatalf("desemparejar sin emparejar: %d", res.code)
		}
		witness := filepath.Join(t.TempDir(), "witness")
		res = runCLI(t, []string{"pedir", "--motivo", "x", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUnpaired {
			t.Fatalf("pedir sin emparejar: %d", res.code)
		}
	})
	t.Run("emparejado_y_desemparejar", func(t *testing.T) {
		fx := newFixture(t)
		res := runCLI(t, []string{"estado"}, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitOK {
			t.Fatalf("estado: %d %q", res.code, res.err)
		}
		for _, want := range []string{fx.fake.URL(), fx.mailbox, "POCO falso"} {
			if !strings.Contains(res.out, want) {
				t.Fatalf("estado sin %q: %q", want, res.out)
			}
		}
		assertNoSecret(t, "estado", res.out, []byte(protocol.B64(fx.pairSec)))
		assertNoSecret(t, "estado", res.out, []byte(fx.pcToken))
		res = runCLI(t, []string{"desemparejar"}, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitOK {
			t.Fatalf("desemparejar: %d %q", res.code, res.err)
		}
		if fx.fake.MailboxExists(fx.mailbox) {
			t.Fatal("el buzón sigue en el Worker")
		}
		if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
			t.Fatalf("config tras desemparejar: %v", err)
		}
	})
}

func TestChildExitCodes(t *testing.T) {
	fx := newFixture(t)
	res, _, _ := runApproved(t, fx, []string{"pedir", "--motivo", "codigo", "--env", "TOKEN", "--", "sh", "-c", "exit 7"}, []byte("secreto-falso-123"))
	if res.code != 7 {
		t.Fatalf("código del hijo %d, quiero 7", res.code)
	}
	res, _, _ = runApproved(t, fx, []string{"pedir", "--motivo", "senal", "--env", "TOKEN", "--", "sh", "-c", "kill -TERM $$"}, []byte("secreto-falso-123"))
	if res.code != 128+15 {
		t.Fatalf("hijo muerto por señal: código %d, quiero %d", res.code, 128+15)
	}
}

func TestRequestRequesterFromProc(t *testing.T) {
	fx := newFixture(t)
	deps := defaultTestDeps()
	deps.ProcRoot = fakeProcWithAgent(t, "opencode")
	args := []string{"pedir", "--motivo", "requester", "--env", "TOKEN", "--", "sh", "-c", "true"}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, _ := openPending(t, fx, env)
	if req.Requester != "opencode" {
		t.Fatalf("requester %q, quiero opencode", req.Requester)
	}
	// Rechazar para terminar rápido.
	_, res := denyPending(t, fx, env)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied {
		t.Fatalf("código %d", out.code)
	}
}

func TestVenceAcceptedRange(t *testing.T) {
	fx := newFixture(t)
	for _, dur := range []string{"30s", "15m"} {
		witness := filepath.Join(t.TempDir(), "witness")
		args := []string{"pedir", "--motivo", "rango", "--env", "TOKEN", "--vence", dur, "--", "sh", "-c", `touch "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, res := approvePending(t, fx, env, []byte("secreto-falso-123"))
		if req.ExpiresAt-req.CreatedAt != int64(mustDuration(t, dur).Seconds()) {
			t.Fatalf("%s: expires-created=%d", dur, req.ExpiresAt-req.CreatedAt)
		}
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitOK {
			t.Fatalf("%s: código %d", dur, out.code)
		}
	}
}

func mustDuration(t *testing.T, s string) time.Duration {
	t.Helper()
	d, err := time.ParseDuration(s)
	if err != nil {
		t.Fatal(err)
	}
	return d
}
