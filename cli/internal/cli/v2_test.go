package cli

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/desktop"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
)

type agentLookupCall struct {
	mailbox string
	inputs  []protocol.Input
}

type agentRememberCall struct {
	mailbox string
	inputs  []protocol.Input
	values  []string
	expires time.Time
}

type fakeAgent struct {
	mu         sync.Mutex
	lookupFn   func(context.Context, string, []protocol.Input) ([]string, bool, error)
	rememberFn func(context.Context, string, []protocol.Input, []string, time.Time) error
	lookups    []agentLookupCall
	remembers  []agentRememberCall
}

func (f *fakeAgent) Lookup(ctx context.Context, mailbox string, inputs []protocol.Input) ([]string, bool, error) {
	f.mu.Lock()
	f.lookups = append(f.lookups, agentLookupCall{mailbox, append([]protocol.Input(nil), inputs...)})
	fn := f.lookupFn
	f.mu.Unlock()
	if fn == nil {
		return nil, false, nil
	}
	return fn(ctx, mailbox, inputs)
}

func (f *fakeAgent) Remember(ctx context.Context, mailbox string, inputs []protocol.Input, values []string, expires time.Time) error {
	f.mu.Lock()
	f.remembers = append(f.remembers, agentRememberCall{mailbox, append([]protocol.Input(nil), inputs...), append([]string(nil), values...), expires})
	fn := f.rememberFn
	f.mu.Unlock()
	if fn == nil {
		return nil
	}
	return fn(ctx, mailbox, inputs, values, expires)
}

func (f *fakeAgent) lookupCalls() []agentLookupCall {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]agentLookupCall(nil), f.lookups...)
}

func (f *fakeAgent) rememberCalls() []agentRememberCall {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]agentRememberCall(nil), f.remembers...)
}

func newAutoKey(t *testing.T) (*ecdsa.PrivateKey, string) {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	spki, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	return k, protocol.B64(spki)
}

func setAutoKey(t *testing.T, fx *testFixture, key string) {
	t.Helper()
	fx.cfg.AutoKey = key
	if err := config.SaveConfig(fx.cfg); err != nil {
		t.Fatal(err)
	}
}

func TestRequestUsesV2AndAutoKeyReplaceAndClear(t *testing.T) {
	fx := newFixture(t)
	_, auto1 := newAutoKey(t)
	_, auto2 := newAutoKey(t)
	for i, tc := range []struct {
		key  string
		want string
	}{{auto1, auto1}, {auto2, auto2}, {"", ""}} {
		done, _, _ := startCLI(t, []string{"aprobar", "--motivo", "autoKey"}, &mockTerminal{}, defaultTestDeps())
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatalf("paso %d: %v", i, err)
		}
		req, hash := openPending(t, fx, env)
		if req.V != protocol.VersionV2 {
			t.Fatalf("paso %d: la solicitud no es v2: %d", i, req.V)
		}
		res, err := fx.phone.ApproveV2(req, hash, nil, time.Now(), 0, tc.key)
		if err != nil {
			t.Fatal(err)
		}
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitOK {
			t.Fatalf("paso %d: código %d, err=%q", i, out.code, out.err)
		}
		cfg, err := config.LoadConfig()
		if err != nil {
			t.Fatal(err)
		}
		if cfg.AutoKey != tc.want {
			t.Fatalf("paso %d: autoKey guardada %q, quiero %q", i, cfg.AutoKey, tc.want)
		}
	}
}

func TestES256AAutoDeliveryNoticeAndKeepAutoKey(t *testing.T) {
	fx := newFixture(t)
	auto, autoB64 := newAutoKey(t)
	setAutoKey(t, fx, autoB64)
	rec := &noticeRecorder{}
	deps := defaultTestDeps()
	deps.Notify = rec.notify
	secret := "SECRETO-V2-AUTOMATICO-123"
	witness := filepath.Join(t.TempDir(), "witness")
	script := `printf '%s' "$TOKEN" > "$1"; printf '%s' "$TOKEN"`
	args := []string{"pedir", "--motivo", "entrega automática", "--env", "TOKEN=@cred-falsa", "--", "sh", "-c", script, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, hash := openPending(t, fx, env)
	if req.V != protocol.VersionV2 || len(req.Inputs) != 1 || req.Inputs[0].Saved != "cred-falsa" {
		t.Fatalf("solicitud inesperada: %+v", req)
	}
	res, err := fx.phone.ApproveAuto(req, hash, []string{secret}, time.Now(), auto)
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
	if !strings.Contains(out.err, "Entregado automáticamente por el celular.") {
		t.Fatalf("falta aviso de entrega automática en stderr: %q", out.err)
	}
	assertNoSecret(t, "stdout", out.out, []byte(secret))
	assertNoSecret(t, "stderr", out.err, []byte(secret))
	shown, _ := rec.snapshot()
	var autoNotice *desktop.Notice
	for i := range shown {
		if shown[i].Summary == "Visto Bueno: entrega automática" {
			autoNotice = &shown[i]
		}
	}
	if autoNotice == nil {
		t.Fatalf("no se mostró el aviso de entrega automática: %+v", shown)
	}
	for _, want := range []string{"cred-falsa", "sh"} {
		if !strings.Contains(autoNotice.Body, want) {
			t.Fatalf("falta %q en el aviso: %q", want, autoNotice.Body)
		}
	}
	assertNoSecret(t, "aviso", autoNotice.Body, []byte(secret))
	cfg, err := config.LoadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.AutoKey != autoB64 {
		t.Fatal("ES256A borró la autoKey guardada")
	}
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestES256ARejectedWithoutAutoKeyOrSavedInputs(t *testing.T) {
	t.Run("sin autoKey guardada", func(t *testing.T) {
		fx := newFixture(t)
		auto, _ := newAutoKey(t)
		witness := filepath.Join(t.TempDir(), "witness")
		done, _, _ := startCLI(t, []string{"pedir", "--motivo", "auto", "--env", "TOKEN=@cred", "--", "sh", "-c", `touch "$1"`, "sh", witness}, &mockTerminal{}, defaultTestDeps())
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, hash := openPending(t, fx, env)
		res, err := fx.phone.ApproveAuto(req, hash, []string{"secreto-falso"}, time.Now(), auto)
		if err != nil {
			t.Fatal(err)
		}
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitVerification {
			t.Fatalf("código %d, quiero %d (err=%q)", out.code, ExitVerification, out.err)
		}
		if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("se ejecutó el comando con ES256A sin autoKey guardada")
		}
		if strings.Contains(out.err, "Entregado automáticamente") {
			t.Fatal("anunció entrega automática tras rechazar")
		}
	})
	t.Run("input sin saved", func(t *testing.T) {
		fx := newFixture(t)
		auto, autoB64 := newAutoKey(t)
		setAutoKey(t, fx, autoB64)
		witness := filepath.Join(t.TempDir(), "witness")
		done, _, _ := startCLI(t, []string{"pedir", "--motivo", "auto", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}, &mockTerminal{}, defaultTestDeps())
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, hash := openPending(t, fx, env)
		res, err := fx.phone.ApproveAuto(req, hash, []string{"secreto-falso"}, time.Now(), auto)
		if err != nil {
			t.Fatal(err)
		}
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitVerification {
			t.Fatalf("código %d, quiero %d (err=%q)", out.code, ExitVerification, out.err)
		}
		if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("se ejecutó el comando con un input sin saved")
		}
	})
}

func TestRememberCalledWithExpiryAndErrorDoesNotFail(t *testing.T) {
	t.Run("llamada correcta", func(t *testing.T) {
		fx := newFixture(t)
		agent := &fakeAgent{}
		deps := defaultTestDeps()
		deps.Agent = agent
		witness := filepath.Join(t.TempDir(), "witness")
		args := []string{"pedir", "--motivo", "recordar", "--env", "TOKEN=@cred", "--env", "OTRO", "--", "sh", "-c", `printf '%s|%s' "$TOKEN" "$OTRO" > "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, hash := openPending(t, fx, env)
		values := []string{"secreto-recordado-123", "texto-recordado"}
		decided := time.Now()
		res, err := fx.phone.ApproveV2(req, hash, values, decided, 3600, "")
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
		assertFileContent(t, witness, []byte(values[0]+"|"+values[1]))
		calls := agent.rememberCalls()
		if len(calls) != 1 {
			t.Fatalf("llamadas a Remember=%d, quiero 1", len(calls))
		}
		call := calls[0]
		if call.mailbox != fx.mailbox || !slices.Equal(call.inputs, req.Inputs) || !slices.Equal(call.values, values) {
			t.Fatalf("Remember con argumentos inesperados: %+v", call)
		}
		wantExpires := time.Unix(decided.Unix()+3600, 0)
		if !call.expires.Equal(wantExpires) {
			t.Fatalf("vencimiento %v, quiero %v", call.expires, wantExpires)
		}
	})

	t.Run("error del agente no rompe", func(t *testing.T) {
		fx := newFixture(t)
		agent := &fakeAgent{rememberFn: func(context.Context, string, []protocol.Input, []string, time.Time) error {
			return errors.New("detalle-interno-secreto")
		}}
		deps := defaultTestDeps()
		deps.Agent = agent
		witness := filepath.Join(t.TempDir(), "witness")
		args := []string{"pedir", "--motivo", "recordar", "--env", "TOKEN=@cred", "--", "sh", "-c", `printf '%s' "$TOKEN" > "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, hash := openPending(t, fx, env)
		secret := "secreto-recordado-error"
		res, err := fx.phone.ApproveV2(req, hash, []string{secret}, time.Now(), 600, "")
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
		if !strings.Contains(out.err, "Aviso:") {
			t.Fatalf("no avisó del fallo del agente: %q", out.err)
		}
		if strings.Contains(out.err, "detalle-interno-secreto") {
			t.Fatalf("filtró detalles del agente: %q", out.err)
		}
		assertNoSecret(t, "stderr", out.err, []byte(secret))
		assertNoSecret(t, "stdout", out.out, []byte(secret))
	})
}

func TestAgentLookupAvoidsWorkerAndExecutes(t *testing.T) {
	fx := newFixture(t)
	secret := "SECRETO-RECORDADO-12345"
	agent := &fakeAgent{lookupFn: func(_ context.Context, mailbox string, inputs []protocol.Input) ([]string, bool, error) {
		if mailbox != fx.mailbox || len(inputs) != 1 || inputs[0].Saved != "cred" {
			return nil, false, nil
		}
		return []string{secret}, true, nil
	}}
	rec := &noticeRecorder{}
	deps := defaultTestDeps()
	deps.Agent = agent
	deps.Notify = rec.notify
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "recordado", "--env", "TOKEN=@cred", "--", "sh", "-c", `printf '%s' "$TOKEN" > "$1"; printf '%s' "$TOKEN"`, "sh", witness}
	out := runCLI(t, args, &mockTerminal{}, deps)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	assertFileContent(t, witness, []byte(secret))
	if got := fx.fake.Count("POST", "/v1/mailboxes/"+fx.mailbox+"/requests"); got != 0 {
		t.Fatalf("se contactó al Worker para crear la solicitud: %d", got)
	}
	if got := fx.fake.Count("GET", "/v1/mailboxes/"+fx.mailbox+"/requests/"+strings.Repeat("x", 1)+"/response"); got != 0 {
		t.Fatalf("se contactó al Worker para respuesta: %d", got)
	}
	if !strings.Contains(out.err, "Usando valores recordados en este PC.") {
		t.Fatalf("falta aviso en stderr: %q", out.err)
	}
	assertNoSecret(t, "stdout", out.out, []byte(secret))
	assertNoSecret(t, "stderr", out.err, []byte(secret))
	shown, _ := rec.snapshot()
	if len(shown) != 1 {
		t.Fatalf("avisos=%d, quiero 1", len(shown))
	}
	for _, want := range []string{"cred", "sh"} {
		if !strings.Contains(shown[0].Body, want) {
			t.Fatalf("falta %q en el aviso: %q", want, shown[0].Body)
		}
	}
	assertNoSecret(t, "aviso", shown[0].Body, []byte(secret))
	calls := agent.lookupCalls()
	if len(calls) != 1 || calls[0].mailbox != fx.mailbox {
		t.Fatalf("Lookup inesperado: %+v", calls)
	}
}

func TestAgentLookupErrorsFallBackToPhone(t *testing.T) {
	t.Run("error de agente", func(t *testing.T) {
		fx := newFixture(t)
		agent := &fakeAgent{lookupFn: func(context.Context, string, []protocol.Input) ([]string, bool, error) {
			return nil, false, errors.New("detalle-interno-agente")
		}}
		deps := defaultTestDeps()
		deps.Agent = agent
		witness := filepath.Join(t.TempDir(), "witness")
		args := []string{"pedir", "--motivo", "respaldo", "--env", "TOKEN=@cred", "--", "sh", "-c", `printf '%s' "$TOKEN" > "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, hash := openPending(t, fx, env)
		secret := "secreto-respaldo-123"
		res, err := fx.phone.ApproveV2(req, hash, []string{secret}, time.Now(), 0, "")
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
		if !strings.Contains(out.err, "Aviso:") {
			t.Fatalf("no avisó del fallo del agente: %q", out.err)
		}
		if strings.Contains(out.err, "detalle-interno-agente") {
			t.Fatalf("filtró detalles del agente: %q", out.err)
		}
		assertNoSecret(t, "stderr", out.err, []byte(secret))
	})
	t.Run("respuesta ok inválida se ignora", func(t *testing.T) {
		fx := newFixture(t)
		agent := &fakeAgent{lookupFn: func(context.Context, string, []protocol.Input) ([]string, bool, error) {
			return []string{"valor-que-no-debe-usarse"}, true, nil
		}}
		deps := defaultTestDeps()
		deps.Agent = agent
		witness := filepath.Join(t.TempDir(), "witness")
		args := []string{"pedir", "--motivo", "sin saved", "--env", "TOKEN", "--", "sh", "-c", `printf '%s' "$TOKEN" > "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		req, hash := openPending(t, fx, env)
		secret := "secreto-del-celular"
		res, err := fx.phone.ApproveV2(req, hash, []string{secret}, time.Now(), 0, "")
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
		if strings.Contains(out.err, "Usando valores recordados en este PC.") {
			t.Fatalf("usó una respuesta de agente inválida: %q", out.err)
		}
		if !strings.Contains(out.err, "Aviso:") {
			t.Fatalf("no avisó: %q", out.err)
		}
	})
}

// Comprueba que el aviso de escritorio no se muestre si no hay Notify.
func TestAutoNoticeWithoutNotifyIsNoop(t *testing.T) {
	a := &app{deps: &Deps{}}
	a.showAutoNotice([]protocol.Input{{Name: "A", Saved: "cred"}}, []string{"/bin/sh"})
	_ = desktop.Notice{}
}
