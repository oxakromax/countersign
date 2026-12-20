package cli

import (
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/desktop"
)

type noticeRecorder struct {
	mu     sync.Mutex
	shown  []desktop.Notice
	closed int
}

func (r *noticeRecorder) notify(n desktop.Notice) func() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.shown = append(r.shown, n)
	return func() {
		r.mu.Lock()
		defer r.mu.Unlock()
		r.closed++
	}
}

func (r *noticeRecorder) snapshot() ([]desktop.Notice, int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]desktop.Notice(nil), r.shown...), r.closed
}

// waitShown espera el primer aviso. La solicitud llega al Worker un instante
// antes de que csign lo muestre, así que mirar enseguida sería una carrera.
func (r *noticeRecorder) waitShown(t *testing.T) ([]desktop.Notice, int) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		if shown, closed := r.snapshot(); len(shown) > 0 {
			return shown, closed
		}
		if time.Now().After(deadline) {
			t.Fatal("el aviso no apareció")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func TestPendingNoticeShownAndClosedOnDeny(t *testing.T) {
	fx := newFixture(t)
	rec := &noticeRecorder{}
	deps := defaultTestDeps()
	deps.Notify = rec.notify
	args := []string{"pedir", "--motivo", "subir\nla versión <b>1.4</b>", "--env", "NPM_TOKEN", "--", "sh", "-c", "true"}
	done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	shown, closed := rec.waitShown(t)
	if len(shown) != 1 || closed != 0 {
		t.Fatalf("aviso mientras espera: mostrados=%d cerrados=%d", len(shown), closed)
	}
	body := shown[0].Body
	for _, want := range []string{"subir la versión <b>1.4</b>", "$ sh -c true", "Pide: NPM_TOKEN", "Vence a las "} {
		if !strings.Contains(body, want) {
			t.Fatalf("falta %q en el aviso: %q", want, body)
		}
	}
	if strings.Contains(body, "/sh") {
		t.Fatalf("el aviso debe mostrar solo el nombre del programa: %q", body)
	}
	_, res := denyPending(t, fx, env)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied {
		t.Fatalf("código %d", out.code)
	}
	if _, closed := rec.snapshot(); closed != 1 {
		t.Fatalf("el aviso no se cerró al terminar: %d", closed)
	}
}

func TestPendingNoticeClosedOnApproval(t *testing.T) {
	fx := newFixture(t)
	rec := &noticeRecorder{}
	deps := defaultTestDeps()
	deps.Notify = rec.notify
	args := []string{"aprobar", "--motivo", "desplegar", "--", "sh", "-c", "true"}
	res := runApprovedWithDeps(t, fx, args, deps)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if shown, closed := rec.snapshot(); len(shown) != 1 || closed != 1 {
		t.Fatalf("mostrados=%d cerrados=%d", len(shown), closed)
	}
}

func TestNoNoticeWhenRequestNotCreated(t *testing.T) {
	newFixture(t)
	rec := &noticeRecorder{}
	deps := defaultTestDeps()
	deps.Notify = rec.notify
	res := runCLI(t, []string{"aprobar", "--motivo", "x", "--vence", "1s"}, &mockTerminal{}, deps)
	if res.code != ExitUsage {
		t.Fatalf("código %d", res.code)
	}
	if shown, _ := rec.snapshot(); len(shown) != 0 {
		t.Fatal("no debe avisar si no se creó la solicitud")
	}
}

func TestOneLine(t *testing.T) {
	if got := oneLine("a\tb\nc\u2028d", 50); got != "a b c d" {
		t.Fatalf("%q", got)
	}
	if got := oneLine(strings.Repeat("x", 10), 5); got != "xxxx…" {
		t.Fatalf("%q", got)
	}
}

func TestPendingNoticeDelayedOnlyWhenAllInputsSaved(t *testing.T) {
	t.Run("guardadas: espera y aparece si nadie responde", func(t *testing.T) {
		fx := newFixture(t)
		rec := &noticeRecorder{}
		deps := defaultTestDeps()
		deps.Notify = rec.notify
		deps.NoticeDelay = 300 * time.Millisecond
		args := []string{"pedir", "--motivo", "x", "--env", "TOKEN=@cred-falsa", "--", "sh", "-c", "true"}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		if shown, _ := rec.snapshot(); len(shown) != 0 {
			t.Fatalf("avisó antes de la espera: %+v", shown)
		}
		rec.waitShown(t)
		_, res := denyPending(t, fx, env)
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		awaitResult(t, done, 5*time.Second)
		if _, closed := rec.snapshot(); closed != 1 {
			t.Fatalf("el aviso no se cerró: %d", closed)
		}
	})
	t.Run("no guardadas: aparece de inmediato", func(t *testing.T) {
		fx := newFixture(t)
		rec := &noticeRecorder{}
		deps := defaultTestDeps()
		deps.Notify = rec.notify
		deps.NoticeDelay = time.Hour
		args := []string{"pedir", "--motivo", "x", "--env", "TOKEN", "--", "sh", "-c", "true"}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		rec.waitShown(t) // NoticeDelay es 1 h: si aparece, no esperó
		_, res := denyPending(t, fx, env)
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		awaitResult(t, done, 5*time.Second)
	})
	t.Run("guardadas: respuesta antes de la espera no avisa nunca", func(t *testing.T) {
		fx := newFixture(t)
		rec := &noticeRecorder{}
		deps := defaultTestDeps()
		deps.Notify = rec.notify
		deps.NoticeDelay = 400 * time.Millisecond
		args := []string{"pedir", "--motivo", "x", "--env", "TOKEN=@cred-falsa", "--", "sh", "-c", "true"}
		done, _, _ := startCLI(t, args, &mockTerminal{}, deps)
		env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		_, res := denyPending(t, fx, env)
		if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
			t.Fatal(err)
		}
		awaitResult(t, done, 5*time.Second)
		time.Sleep(600 * time.Millisecond)
		if shown, _ := rec.snapshot(); len(shown) != 0 {
			t.Fatalf("avisó aunque la respuesta llegó antes: %+v", shown)
		}
	})
}
