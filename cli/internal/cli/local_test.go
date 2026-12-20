package cli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/agent"
)

type fakeLocal struct {
	release  chan agent.LocalDecision
	err      error
	canceled atomic.Bool
	calls    atomic.Int32
	got      chan agent.LocalRequest
}

func newFakeLocal() *fakeLocal {
	return &fakeLocal{release: make(chan agent.LocalDecision, 1), got: make(chan agent.LocalRequest, 1)}
}

func (f *fakeLocal) ApproveLocal(ctx context.Context, req agent.LocalRequest) (agent.LocalDecision, error) {
	f.calls.Add(1)
	f.got <- req
	if f.err != nil {
		return agent.LocalDecision{}, f.err
	}
	select {
	case d := <-f.release:
		return d, nil
	case <-ctx.Done():
		f.canceled.Store(true)
		return agent.LocalDecision{}, ctx.Err()
	}
}

func TestLocalApprovalWinsAndCancelsRemote(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "escritorio", "--env", "TOKEN=@cred", "--", "sh", "-c", `printf '%s' "$TOKEN" > "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req := <-local.got
	if req.Mailbox != fx.mailbox || req.Reason != "escritorio" || len(req.Inputs) != 1 || req.Inputs[0].Saved != "cred" {
		t.Fatalf("solicitud local inesperada: %+v", req)
	}
	secret := "VALOR-DEL-ESCRITORIO-123"
	local.release <- agent.LocalDecision{Approved: true, Values: []string{secret}}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	assertFileContent(t, witness, []byte(secret))
	if !strings.Contains(out.err, "Aprobado en el escritorio de este PC.") {
		t.Fatalf("falta aviso: %q", out.err)
	}
	assertNoSecret(t, "stderr", out.err, []byte(secret))
	if got := fx.fake.Count("DELETE", "/v1/mailboxes/"+fx.mailbox+"/requests/"+env.ID); got != 1 {
		t.Fatalf("DELETE de la solicitud remota=%d, quiero 1", got)
	}
}

func TestLocalDenyStopsWithoutRunning(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"aprobar", "--motivo", "negar", "--", "sh", "-c", `printf x > "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	if _, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	<-local.got
	local.release <- agent.LocalDecision{Approved: false}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied {
		t.Fatalf("código %d, quiero %d (err=%q)", out.code, ExitDenied, out.err)
	}
	assertNoFile(t, witness)
}

func TestLocalWrongValueCountFailsClosed(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"pedir", "--motivo", "mal", "--env", "TOKEN", "--", "sh", "-c", `printf x > "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	if _, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	<-local.got
	local.release <- agent.LocalDecision{Approved: true, Values: []string{"a", "b"}}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitVerification {
		t.Fatalf("código %d, quiero %d", out.code, ExitVerification)
	}
	assertNoFile(t, witness)
}

func TestPhoneWinsClosesLocalWindow(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"aprobar", "--motivo", "celular", "--", "sh", "-c", `printf x > "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	<-local.got
	req, hash := openPending(t, fx, env)
	res, err := fx.phone.ApproveV2(req, hash, nil, time.Now(), 0, "")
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
	assertFileContent(t, witness, []byte("x"))
	if !local.canceled.Load() {
		t.Fatal("la ventana del escritorio no se cerró al responder el celular")
	}
}

func TestLocalUnavailableUsesPhone(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	local.err = errors.New("bóveda cerrada")
	deps := defaultTestDeps()
	deps.Local = local
	witness := filepath.Join(t.TempDir(), "witness")
	args := []string{"aprobar", "--motivo", "sin escritorio", "--", "sh", "-c", `printf x > "$1"`, "sh", witness}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, hash := openPending(t, fx, env)
	res, err := fx.phone.ApproveV2(req, hash, nil, time.Now(), 0, "")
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
	if local.calls.Load() != 1 {
		t.Fatalf("llamadas locales=%d", local.calls.Load())
	}
}

func assertNoFile(t *testing.T, path string) {
	t.Helper()
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("el comando se ejecutó (existe %s)", path)
	}
}

// Si todo lo pedido es guardado, el celular puede entregarlo solo: el
// escritorio no recibe la solicitud si la respuesta llega antes de la espera.
func TestLocalWaitsForSavedInputsAndSkipsWhenPhoneAnswers(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	deps.NoticeDelay = time.Hour
	args := []string{"pedir", "--motivo", "auto", "--env", "TOKEN=@cred", "--", "sh", "-c", "true"}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	req, hash := openPending(t, fx, env)
	res, err := fx.phone.ApproveV2(req, hash, []string{"v"}, time.Now(), 0, "")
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
	if n := local.calls.Load(); n != 0 {
		t.Fatalf("el escritorio recibió la solicitud %d veces; no debió", n)
	}
}

// Con datos que no están guardados no hay espera: el escritorio la recibe ya.
func TestLocalImmediateWhenInputsNotSaved(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	deps.NoticeDelay = time.Hour
	args := []string{"pedir", "--motivo", "dato", "--env", "TOKEN", "--", "sh", "-c", "true"}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	if _, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	select {
	case <-local.got:
	case <-time.After(3 * time.Second):
		t.Fatal("el escritorio no recibió la solicitud de inmediato")
	}
	local.release <- agent.LocalDecision{Approved: false}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied {
		t.Fatalf("código %d", out.code)
	}
}
