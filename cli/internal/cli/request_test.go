package cli

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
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

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/worker"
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

func runApprovedValues(t *testing.T, fx *testFixture, args []string, values []string) (cliResult, protocol.Request, protocol.Envelope) {
	t.Helper()
	return runApprovedValuesWithDeps(t, fx, args, values, defaultTestDeps())
}

func runApprovedWithDeps(t *testing.T, fx *testFixture, args []string, deps *Deps) cliResult {
	t.Helper()
	res, _, _ := runApprovedValuesWithDeps(t, fx, args, nil, deps)
	return res
}

func runApprovedValuesWithDeps(t *testing.T, fx *testFixture, args []string, values []string, deps *Deps) (cliResult, protocol.Request, protocol.Envelope) {
	t.Helper()
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, res := approvePending(t, fx, env, values)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	resCLI := awaitResult(t, done, 5*time.Second)
	return resCLI, req, env
}

func runApproved(t *testing.T, fx *testFixture, args []string, secret []byte) (cliResult, protocol.Request, protocol.Envelope) {
	t.Helper()
	var values []string
	if secret != nil {
		values = []string{string(secret)}
	}
	return runApprovedValues(t, fx, args, values)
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
	if len(req.Inputs) != 1 || req.Inputs[0] != (protocol.Input{Name: "TOKEN", Type: protocol.TypeSecret}) || req.Reason != "publicar el paquete" {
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
	res, err := fx.phone.Approve(req, hash, []string{secret}, time.Now())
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
	script := `cat > "$1"; sed -n '1p' "$1"; printf '|'; sed -n '2p' "$1"`
	args := []string{"pedir", "--motivo", "leer por stdin", "--stdin", "--", "sh", "-c", script, "sh", witness}
	res, req, env := runApproved(t, fx, args, secret)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if len(req.Inputs) != 1 || req.Inputs[0] != (protocol.Input{Name: "STDIN", Type: protocol.TypeSecret}) {
		t.Fatalf("inputs inesperados: %+v", req.Inputs)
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

func TestPedirMultipleFieldsInOrder(t *testing.T) {
	fx := newFixture(t)
	t.Setenv("STDIN", "heredado-que-no-debe-llegar")
	witness := filepath.Join(t.TempDir(), "witness")
	secretA := "SECRETO-A-12345"
	textB := "texto-visible-B"
	secretC := "SECRETO-C-67890"
	stdinD := "SECRETO-D-ENTRADA"
	script := `if [ "${STDIN+x}" = x ]; then exit 9; fi; printf '%s|%s|%s|' "$A" "$B" "$C" > "$1"; cat >> "$1"; cat "$1"`
	args := []string{
		"pedir", "--motivo", "varios campos",
		"--env", "A=@cred-a",
		"--texto", "B=@cred-b",
		"--env", "C",
		"--stdin=@cred-d",
		"--etiqueta", "A=Primer secreto",
		"--etiqueta", "B=Texto visible",
		"--etiqueta", "C=Tercer campo",
		"--etiqueta", "STDIN=Por entrada",
		"--", "sh", "-c", script, "sh", witness,
	}
	res, req, env := runApprovedValues(t, fx, args, []string{secretA, textB, secretC, stdinD})
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	wantInputs := []protocol.Input{
		{Name: "A", Label: "Primer secreto", Type: protocol.TypeSecret, Saved: "cred-a"},
		{Name: "B", Label: "Texto visible", Type: protocol.TypeText, Saved: "cred-b"},
		{Name: "C", Label: "Tercer campo", Type: protocol.TypeSecret},
		{Name: "STDIN", Label: "Por entrada", Type: protocol.TypeSecret, Saved: "cred-d"},
	}
	if len(req.Inputs) != len(wantInputs) {
		t.Fatalf("inputs %+v, quiero %+v", req.Inputs, wantInputs)
	}
	for i := range wantInputs {
		if req.Inputs[i] != wantInputs[i] {
			t.Fatalf("input[%d]=%+v, quiero %+v", i, req.Inputs[i], wantInputs[i])
		}
	}
	wantWitness := secretA + "|" + textB + "|" + secretC + "|" + stdinD
	assertFileContent(t, witness, []byte(wantWitness))
	if !strings.Contains(res.out, textB) {
		t.Fatalf("no entregó el texto visible: %q", res.out)
	}
	if strings.Count(res.out, "[oculto]") < 3 {
		t.Fatalf("no ocultó los tres secretos: %q", res.out)
	}
	for _, secret := range []string{secretA, secretC, stdinD} {
		assertNoSecret(t, "stdout", res.out, []byte(secret))
		assertNoSecret(t, "stderr", res.err, []byte(secret))
	}
	assertNoSecretOnDisk(t, fx.home, []byte(secretA))
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestWrongValueCountDoesNotExecute(t *testing.T) {
	cases := []struct {
		name   string
		values []string
	}{
		{"vacio", []string{}},
		{"pocos", []string{"solo-uno"}},
		{"muchos", []string{"uno", "dos", "tres"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fx := newFixture(t)
			witness := filepath.Join(t.TempDir(), "witness")
			args := []string{"pedir", "--motivo", "cantidad", "--env", "A", "--env", "B", "--", "sh", "-c", `touch "$1"`, "sh", witness}
			done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			_, res := approvePending(t, fx, env, tc.values)
			if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
				t.Fatal(err)
			}
			out := awaitResult(t, done, 5*time.Second)
			if out.code != ExitVerification {
				t.Fatalf("código %d, quiero %d (err=%q)", out.code, ExitVerification, out.err)
			}
			if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("el comando se ejecutó con cantidad de valores incorrecta")
			}
			if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
				t.Fatal("solicitud no borrada")
			}
		})
	}
}

func TestOverlappingSecretsRedacted(t *testing.T) {
	fx := newFixture(t)
	short := "SECRETO-FINAL"
	long := "INICIO-SECRETO-FINAL"
	script := `printf '%s\n%s\n' "$CORTO" "$LARGO"; printf '%s\n%s\n' "$CORTO" "$LARGO" >&2`
	args := []string{"pedir", "--motivo", "solapados", "--env", "CORTO", "--env", "LARGO", "--", "sh", "-c", script}
	res, _, _ := runApprovedValues(t, fx, args, []string{short, long})
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if res.out != "[oculto]\n[oculto]\n" {
		t.Fatalf("stdout inesperado: %q", res.out)
	}
	if res.err != "[oculto]\n[oculto]\n" {
		t.Fatalf("stderr inesperado: %q", res.err)
	}
	if strings.Contains(res.out+res.err, "INICIO") || strings.Contains(res.out+res.err, "SECRETO") {
		t.Fatal("fragmento de secreto solapado apareció en la salida")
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
	if len(req.Inputs) != 0 || req.EphPub != "" {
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

func TestAprobarSinComando(t *testing.T) {
	t.Run("aprobado", func(t *testing.T) {
		fx := newFixture(t)
		done, _, _ := startCLI(t, []string{"aprobar", "--motivo", "solo aprobar"}, &mockTerminal{}, defaultTestDeps())
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, res := approvePending(t, fx, env, nil)
		if len(req.Inputs) != 0 || len(req.Command) != 0 || req.EphPub != "" || req.Reason != "solo aprobar" {
			t.Fatalf("solicitud inesperada: %+v", req)
		}
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitOK {
			t.Fatalf("código %d, err=%q", out.code, out.err)
		}
		if out.out != "" {
			t.Fatalf("stdout inesperado: %q", out.out)
		}
		if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
			t.Fatal("solicitud no borrada")
		}
	})
	t.Run("rechazado", func(t *testing.T) {
		fx := newFixture(t)
		done, _, _ := startCLI(t, []string{"aprobar", "--motivo", "solo aprobar"}, &mockTerminal{}, defaultTestDeps())
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, _ := openPending(t, fx, env)
		if len(req.Inputs) != 0 || len(req.Command) != 0 {
			t.Fatalf("solicitud inesperada: %+v", req)
		}
		_, res := denyPending(t, fx, env)
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitDenied {
			t.Fatalf("código %d, quiero %d", out.code, ExitDenied)
		}
		if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
			t.Fatal("solicitud no borrada")
		}
	})
}

func TestPreguntarSuccess(t *testing.T) {
	fx := newFixture(t)
	args := []string{
		"preguntar", "--motivo", "datos personales",
		"--texto", "NOMBRE",
		"--texto", "OTRO=@cred-guardada",
		"--etiqueta", "NOMBRE=Tu nombre",
		"--etiqueta", "OTRO=Otro dato",
		"--vence", "2m",
	}
	values := []string{"Ada Lovelace", "valor con < & >"}
	res, req, env := runApprovedValues(t, fx, args, values)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	wantInputs := []protocol.Input{
		{Name: "NOMBRE", Label: "Tu nombre", Type: protocol.TypeText},
		{Name: "OTRO", Label: "Otro dato", Type: protocol.TypeText, Saved: "cred-guardada"},
	}
	if len(req.Inputs) != len(wantInputs) {
		t.Fatalf("inputs %+v", req.Inputs)
	}
	for i := range wantInputs {
		if req.Inputs[i] != wantInputs[i] {
			t.Fatalf("input[%d]=%+v, quiero %+v", i, req.Inputs[i], wantInputs[i])
		}
	}
	if len(req.Command) != 0 || req.EphPub == "" {
		t.Fatalf("solicitud inesperada: %+v", req)
	}
	if req.ExpiresAt-req.CreatedAt != 120 {
		t.Fatalf("vence de preguntar: expires-created=%d", req.ExpiresAt-req.CreatedAt)
	}
	var got map[string]string
	if err := json.Unmarshal([]byte(res.out), &got); err != nil {
		t.Fatalf("stdout no es JSON: %q (%v)", res.out, err)
	}
	if len(got) != 2 || got["NOMBRE"] != values[0] || got["OTRO"] != values[1] {
		t.Fatalf("JSON inesperado: %v", got)
	}
	if res.err != "" {
		t.Fatalf("stderr inesperado: %q", res.err)
	}
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestPreguntarDenied(t *testing.T) {
	fx := newFixture(t)
	args := []string{"preguntar", "--motivo", "dato", "--texto", "NOMBRE"}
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
	if out.out != "" {
		t.Fatalf("imprimió JSON tras rechazo: %q", out.out)
	}
}

func TestPreguntarRejectsSecrets(t *testing.T) {
	fx := newFixture(t)
	cases := [][]string{
		{"preguntar", "--motivo", "x", "--env", "TOKEN"},
		{"preguntar", "--motivo", "x", "--env=TOKEN"},
		{"preguntar", "--motivo", "x", "--stdin"},
		{"preguntar", "--motivo", "x", "--stdin=@cred"},
		{"preguntar", "--motivo", "x", "--texto", "A", "--env", "B"},
		{"preguntar", "--motivo", "x", "--texto", "A", "--stdin"},
		{"preguntar", "--motivo", "x"},
		{"preguntar", "--motivo", "x", "--texto", "A", "--", "sh", "-c", "true"},
	}
	for i, args := range cases {
		res := runCLI(t, args, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUsage {
			t.Errorf("caso %d %v: código %d, quiero %d (err=%q)", i, args, res.code, ExitUsage, res.err)
		}
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se enviaron %d solicitudes a preguntar inválido", n)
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
	_, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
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
	res, err := fx.phone.Approve(req, hash, []string{string(secret)}, time.Now())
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
	witness1 := filepath.Join(t.TempDir(), "witness1")
	secret1 := []byte("secreto-primero-123")
	args1 := []string{"pedir", "--motivo", "primera", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness1}
	done1, _, _ := startCLI(t, args1, &mockTerminal{}, defaultTestDeps())
	env1, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req1, hash1 := openPending(t, fx, env1)
	res1, err := fx.phone.Approve(req1, hash1, []string{string(secret1)}, time.Now())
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
	res, err := attacker.Approve(req, hash, []string{string(secret)}, time.Now())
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
	_, res := approveOne(t, fx, env, secret)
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
		"NPM_CONFIG_NODE_OPTIONS", "BASH_FUNC_x%%", "1MAL", "MAL-NOMBRE", "A=B", "",
		"path", "python_token", "NODE_DEBUG", "YARN_CACHE_FOLDER",
		"GIT_CONFIG_COUNT", "GIT_PROXY_COMMAND",
	}
	for _, flag := range []string{"--env", "--texto"} {
		for _, name := range names {
			witness := filepath.Join(t.TempDir(), "witness")
			args := []string{"pedir", "--motivo", "peligroso", flag, name, "--", "sh", "-c", `touch "$1"`, "sh", witness}
			res := runCLI(t, args, &mockTerminal{}, defaultTestDeps())
			if res.code != ExitUsage {
				t.Errorf("%s %q: código %d, quiero %d (err=%q)", flag, name, res.code, ExitUsage, res.err)
			}
			if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("%s %q: ejecutó el comando", flag, name)
			}
		}
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se enviaron %d solicitudes con entornos peligrosos", n)
	}
}

func TestLiteralValueErrorDoesNotRepeatValue(t *testing.T) {
	fx := newFixture(t)
	literal := "valor-literal-ultra-secreto-123"
	cases := [][]string{
		{"pedir", "--motivo", "x", "--env", "X=" + literal, "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--texto", "X=" + literal, "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--stdin=" + literal, "--", "sh", "-c", "true"},
		{"preguntar", "--motivo", "x", "--texto", "X=" + literal},
	}
	for i, args := range cases {
		res := runCLI(t, args, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitUsage {
			t.Errorf("caso %d: código %d, quiero %d", i, res.code, ExitUsage)
		}
		if strings.Contains(res.err, literal) {
			t.Errorf("caso %d: el error repitió el valor literal: %q", i, res.err)
		}
	}
	if n := fx.fake.Count(http.MethodPost, "/v1/mailboxes/"+fx.mailbox+"/requests"); n != 0 {
		t.Fatalf("se enviaron %d solicitudes con valores literales", n)
	}
}

func TestUsageErrors(t *testing.T) {
	fx := newFixture(t)
	cases := [][]string{
		{},
		{"desconocido"},
		{"pedir", "--env", "TOKEN", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--vence", "10s", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--vence", "16m", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--desconocida", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--env", "TOKEN", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "A", "--texto", "A", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--stdin", "--stdin", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "A", "--env", "B", "--env", "C", "--env", "D", "--env", "E", "--env", "F", "--env", "G", "--env", "H", "--env", "I", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--etiqueta", "OTRO=desc", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--etiqueta", "TOKEN", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN", "--etiqueta", "TOKEN=" + strings.Repeat("a", 81), "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN=@CredencialMayus", "--", "sh", "-c", "true"},
		{"pedir", "--motivo", "x", "--env", "TOKEN=@", "--", "sh", "-c", "true"},
		{"aprobar", "--motivo", "x", "--env", "TOKEN", "--", "sh", "-c", "true"},
		{"aprobar", "--motivo", "x", "--texto", "TOKEN"},
		{"aprobar", "--motivo", "x", "--stdin"},
		{"aprobar", "--motivo", "x", "--etiqueta", "A=b"},
		{"aprobar", "--motivo", "x", "--"},
		{"aprobar", "--vence", "10s", "--motivo", "x"},
		{"preguntar", "--motivo", "x"},
		{"preguntar", "--motivo", "x", "--texto", "A", "--vence", "10s"},
		{"preguntar", "--motivo", "x", "--texto", "A", "--vence", "16m"},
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
		t.Setenv("USERPROFILE", os.Getenv("HOME"))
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
		assertNoSecret(t, "estado", res.out, []byte(protocol.B64(fx.root)))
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
	_, res := denyPending(t, fx, env)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied {
		t.Fatalf("código %d", out.code)
	}
}

// El celular avisa si el equipo no coincide con el nombre emparejado: los dos
// deben pasar por la misma adaptación o un nombre raro avisaría siempre.
func TestRequestHostMatchesPairedName(t *testing.T) {
	fx := newFixture(t)
	deps := defaultTestDeps()
	raw := " equipo\u202e\tde " + strings.Repeat("x", 80)
	deps.Hostname = func() (string, error) { return raw, nil }
	done, _, _ := startCLI(t, []string{"pedir", "--motivo", "equipo", "--env", "TOKEN", "--", "true"}, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, _ := openPending(t, fx, env)
	if want := pairing.DeviceName(raw); req.Host != want || !protocol.ValidDeviceName(req.Host) {
		t.Fatalf("host %q, quiero %q", req.Host, want)
	}
	_, res := denyPending(t, fx, env)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	if out := awaitResult(t, done, 5*time.Second); out.code != ExitDenied {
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
		req, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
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

func TestWaitRetriesTransientUntilResponse(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	var attempts atomic.Int32
	fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method != http.MethodGet || !strings.HasSuffix(r.URL.Path, "/response") {
			return false
		}
		switch attempts.Add(1) {
		case 1:
			if hj, ok := w.(http.Hijacker); ok {
				if conn, _, err := hj.Hijack(); err == nil {
					_ = conn.Close()
					return true
				}
			}
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":"busy"}`))
			return true
		case 2:
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":"busy"}`))
			return true
		}
		return false
	})
	args := []string{"pedir", "--motivo", "reintento", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approveOne(t, fx, env, []byte("secreto-reintento-123"))
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	if _, err := os.Stat(witness); err != nil {
		t.Fatalf("el comando no se ejecutó tras recuperarse la red: %v", err)
	}
	if attempts.Load() < 3 {
		t.Fatalf("no reintentó: %d intentos", attempts.Load())
	}
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestWaitRespects429RetryAfter(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	var attempts atomic.Int32
	var firstNanos, secondNanos atomic.Int64
	fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method != http.MethodGet || !strings.HasSuffix(r.URL.Path, "/response") {
			return false
		}
		switch attempts.Add(1) {
		case 1:
			firstNanos.Store(time.Now().UnixNano())
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = w.Write([]byte(`{"error":"rate_limited"}`))
			return true
		case 2:
			secondNanos.Store(time.Now().UnixNano())
		}
		return false
	})
	args := []string{"pedir", "--motivo", "retry-after", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approveOne(t, fx, env, []byte("secreto-retry-after-123"))
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	if _, err := os.Stat(witness); err != nil {
		t.Fatalf("el comando no se ejecutó: %v", err)
	}
	first, second := firstNanos.Load(), secondNanos.Load()
	if first == 0 || second == 0 {
		t.Fatalf("no hubo dos consultas: first=%d second=%d", first, second)
	}
	if elapsed := time.Duration(second - first); elapsed < 900*time.Millisecond {
		t.Fatalf("no respetó Retry-After: esperó %v", elapsed)
	}
}

func TestWaitFatalStatusesNotRetried(t *testing.T) {
	cases := []struct {
		status int
		code   string
		want   int
	}{
		{http.StatusUnauthorized, "unauthorized", ExitUnpaired},
		{http.StatusNotFound, "not_found", ExitExpired},
		{http.StatusGone, "expired", ExitExpired},
	}
	for _, tc := range cases {
		t.Run(http.StatusText(tc.status), func(t *testing.T) {
			fx := newFixture(t)
			var attempts atomic.Int32
			fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
				if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/response") {
					attempts.Add(1)
					w.WriteHeader(tc.status)
					_, _ = w.Write([]byte(`{"error":"` + tc.code + `"}`))
					return true
				}
				return false
			})
			witness := filepath.Join(t.TempDir(), "witness")
			args := []string{"pedir", "--motivo", "fatal", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
			done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
			out := awaitResult(t, done, 5*time.Second)
			if out.code != tc.want {
				t.Fatalf("código %d, quiero %d", out.code, tc.want)
			}
			if attempts.Load() != 1 {
				t.Fatalf("reintentó un estado fatal: %d intentos", attempts.Load())
			}
			if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("el comando se ejecutó")
			}
		})
	}
}

func TestAllowedNodeYarnAuthEnv(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	script := `printf '%s|%s' "$NODE_AUTH_TOKEN" "$YARN_NPM_AUTH_TOKEN" > "$1"`
	args := []string{"pedir", "--motivo", "auth", "--env", "NODE_AUTH_TOKEN", "--env", "YARN_NPM_AUTH_TOKEN", "--", "sh", "-c", script, "sh", witness}
	res, _, _ := runApprovedValues(t, fx, args, []string{"node-token-falso-1", "yarn-token-falso-2"})
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	assertFileContent(t, witness, []byte("node-token-falso-1|yarn-token-falso-2"))
}

func TestStdinDiscardedWarningAndDevNull(t *testing.T) {
	cases := []string{"tuberia", "archivo"}
	for _, tc := range cases {
		t.Run(tc, func(t *testing.T) {
			fx := newFixture(t)
			var in *os.File
			if tc == "tuberia" {
				r, w, err := os.Pipe()
				if err != nil {
					t.Fatal(err)
				}
				if _, err := w.WriteString("dato-que-no-debe-llegar"); err != nil {
					t.Fatal(err)
				}
				_ = w.Close()
				in = r
			} else {
				p := filepath.Join(t.TempDir(), "entrada")
				if err := os.WriteFile(p, []byte("dato-que-no-debe-llegar"), 0o600); err != nil {
					t.Fatal(err)
				}
				f, err := os.Open(p)
				if err != nil {
					t.Fatal(err)
				}
				in = f
			}
			defer in.Close()
			stdinFile := filepath.Join(t.TempDir(), "stdin-recibido")
			args := []string{"pedir", "--motivo", "stdin descartado", "--env", "TOKEN", "--", "sh", "-c", `cat > "$1"`, "sh", stdinFile}
			out, errb := &syncBuffer{}, &syncBuffer{}
			streams := Streams{In: in, Out: out, Err: errb, Terminal: &mockTerminal{}}
			done := make(chan cliResult, 1)
			go func() {
				code := Run(args, streams, defaultTestDeps())
				done <- cliResult{code: code, out: out.String(), err: errb.String()}
			}()
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			_, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
			if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
				t.Fatal(err)
			}
			result := awaitResult(t, done, 5*time.Second)
			if result.code != ExitOK {
				t.Fatalf("código %d, err=%q", result.code, result.err)
			}
			assertFileContent(t, stdinFile, []byte{})
			if !strings.Contains(result.err, "Aviso") || !strings.Contains(result.err, "--stdin") {
				t.Fatalf("no avisó por stderr: %q", result.err)
			}
		})
	}
}

func TestStdinWithFlagDoesNotWarn(t *testing.T) {
	fx := newFixture(t)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	_, _ = w.WriteString("dato-ignorado")
	_ = w.Close()
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "stdin secreto", "--stdin", "--", "sh", "-c", `cat > "$1"`, "sh", witness}
	out, errb := &syncBuffer{}, &syncBuffer{}
	streams := Streams{In: r, Out: out, Err: errb, Terminal: &mockTerminal{}}
	done := make(chan cliResult, 1)
	go func() {
		code := Run(args, streams, defaultTestDeps())
		done <- cliResult{code: code, out: out.String(), err: errb.String()}
	}()
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	secret := []byte("secreto-por-stdin-123")
	_, res := approveOne(t, fx, env, secret)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	result := awaitResult(t, done, 5*time.Second)
	if result.code != ExitOK {
		t.Fatalf("código %d, err=%q", result.code, result.err)
	}
	assertFileContent(t, witness, secret)
	if strings.Contains(result.err, "Aviso") {
		t.Fatalf("avisó aunque había --stdin: %q", result.err)
	}
}

type failOutWriter struct{}

func (failOutWriter) Write([]byte) (int, error) { return 0, errors.New("fallo de escritura") }

func TestChildWriteErrorReturnsRealProcessCode(t *testing.T) {
	for _, tc := range []struct {
		name string
		cmd  string
		want int
	}{
		{"exito", "echo hola", 0},
		{"codigo7", "echo hola; exit 7", 7},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := newFixture(t)
			args := []string{"pedir", "--motivo", "escritura", "--env", "TOKEN", "--", "sh", "-c", tc.cmd}
			out := failOutWriter{}
			errb := &syncBuffer{}
			streams := Streams{In: strings.NewReader(""), Out: out, Err: errb, Terminal: &mockTerminal{}}
			done := make(chan cliResult, 1)
			go func() {
				code := Run(args, streams, defaultTestDeps())
				done <- cliResult{code: code, err: errb.String()}
			}()
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			_, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
			if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
				t.Fatal(err)
			}
			result := awaitResult(t, done, 5*time.Second)
			if result.code != tc.want {
				t.Fatalf("código %d, quiero %d (err=%q)", result.code, tc.want, result.err)
			}
			if strings.Contains(result.err, "No se pudo ejecutar") {
				t.Fatalf("informó fallo de ejecución: %q", result.err)
			}
			if tc.want == 0 && !strings.Contains(result.err, "Aviso") {
				t.Fatalf("no avisó del error de escritura: %q", result.err)
			}
		})
	}
}

func TestWaitRetryStopsAtExpiry(t *testing.T) {
	fx := newFixture(t)
	deps := defaultTestDeps()
	var expired atomic.Bool
	deps.Now = func() time.Time {
		if expired.Load() {
			return time.Now().Add(2 * time.Hour)
		}
		return time.Now()
	}
	fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/response") {
			expired.Store(true)
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":"busy"}`))
			return true
		}
		return false
	})
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "vencer reintento", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitExpired {
		t.Fatalf("código %d, quiero %d", out.code, ExitExpired)
	}
	if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("el comando se ejecutó tras vencer")
	}
}

func TestRetryableWaitErrorClassification(t *testing.T) {
	a := &app{}
	transient := []error{
		context.DeadlineExceeded,
		worker.ErrNetwork,
		&worker.APIError{Status: http.StatusTooManyRequests},
		&worker.APIError{Status: http.StatusInternalServerError},
		&worker.APIError{Status: http.StatusServiceUnavailable},
	}
	for _, err := range transient {
		if !a.retryableWaitError(err) {
			t.Errorf("%v debería ser reintentable", err)
		}
	}
	fatal := []error{
		context.Canceled,
		worker.ErrBadPayload,
		&worker.APIError{Status: http.StatusUnauthorized},
		&worker.APIError{Status: http.StatusNotFound},
		&worker.APIError{Status: http.StatusGone},
		&worker.APIError{Status: http.StatusBadRequest},
	}
	for _, err := range fatal {
		if a.retryableWaitError(err) {
			t.Errorf("%v no debería ser reintentable", err)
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
