package pairing

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/zalando/go-keyring"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/fakeworker"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

func setup(t *testing.T) (*fakeworker.Fake, Options) {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("USERPROFILE", os.Getenv("HOME"))
	keyring.MockInit()
	fake := fakeworker.New()
	t.Cleanup(fake.Close)
	client, err := worker.NewClient(fake.URL(), worker.Options{RetryBase: time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	return fake, Options{URL: fake.URL(), Client: client, Hostname: "pc-falso", PollInterval: 5 * time.Millisecond}
}

// matched returns a session whose code was already checked.
func matched(t *testing.T, fake *fakeworker.Fake, opts Options) (*Session, protocol.Paired) {
	t.Helper()
	s, err := Start(context.Background(), opts)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := protocol.UnB64(strings.TrimPrefix(s.URI(), "countersign://pair?d="))
	if err != nil {
		t.Fatal(err)
	}
	var p Payload
	if err := json.Unmarshal(raw, &p); err != nil {
		t.Fatal(err)
	}
	secret, _ := protocol.UnB64(p.K)
	commit, _ := protocol.UnB64(p.C)
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sp, err := protocol.NewSimulatedPairing(p.M, secret, commit, key, "POCO falso")
	if err != nil {
		t.Fatal(err)
	}
	_, pairToken, err := protocol.DerivePairKeys(secret, p.M)
	if err != nil {
		t.Fatal(err)
	}
	if status, err := fake.PutOfferRaw(pairToken, p.M, sp.Offer); err != nil || status != http.StatusNoContent {
		t.Fatalf("oferta: HTTP %d %v", status, err)
	}
	if err := s.WaitPhone(context.Background()); err != nil {
		t.Fatal(err)
	}
	reveal, err := fake.WaitForReveal(pairToken, p.M, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	paired, err := sp.Finish(reveal)
	if err != nil {
		t.Fatal(err)
	}
	if ok, _, err := s.CheckCode(paired.SAS); !ok || err != nil {
		t.Fatalf("código: %v %v", ok, err)
	}
	return s, paired
}

func kindOf(err error) Kind {
	var pe *Error
	if errors.As(err, &pe) {
		return pe.Kind
	}
	return 0
}

// The terminal and the agent may finish at the same time: one wins complete.
func TestFinishAtTheSameTime(t *testing.T) {
	fake, opts := setup(t)
	saveSecrets = func(root, seed []byte, token string) error {
		time.Sleep(50 * time.Millisecond)
		return config.SaveSecrets(root, seed, token)
	}
	t.Cleanup(func() { saveSecrets = config.SaveSecrets })
	var sessions []*Session
	roots := map[string]string{}
	for range 3 {
		s, paired := matched(t, fake, opts)
		sessions = append(sessions, s)
		roots[s.Mailbox()] = string(paired.Root)
	}
	errs := make([]error, len(sessions))
	var wg sync.WaitGroup
	for i, s := range sessions {
		wg.Go(func() {
			errs[i] = s.Finish(context.Background())
			if err := s.Close(); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	won := 0
	for _, err := range errs {
		if err == nil {
			won++
		} else if kindOf(err) != KindPaired {
			t.Errorf("error inesperado: %v", err)
		}
	}
	if won != 1 {
		t.Fatalf("terminaron bien %d, quiero 1", won)
	}
	cfg, err := config.LoadConfig()
	if err != nil {
		t.Fatal(err)
	}
	ident, err := config.LoadIdentity(cfg)
	if err != nil || string(ident.Root) != roots[cfg.Mailbox] {
		t.Fatalf("las llaves y la configuración no son del mismo emparejamiento: %v", err)
	}
	if ids := fake.MailboxIDs(); len(ids) != 1 || ids[0] != cfg.Mailbox {
		t.Fatalf("buzones en el Worker: %v", ids)
	}
}

func TestKeyringThatDoesNotAnswer(t *testing.T) {
	fake, opts := setup(t)
	answer := make(chan struct{})
	checkKeyring = func() error { <-answer; return nil }
	saveSecrets = func(root, seed []byte, token string) error {
		<-answer
		return config.SaveSecrets(root, seed, token)
	}
	deleted := make(chan struct{})
	deleteSecrets = func() error {
		defer close(deleted)
		return config.DeleteSecrets()
	}
	t.Cleanup(func() {
		checkKeyring, saveSecrets, deleteSecrets = config.CheckKeyring, config.SaveSecrets, config.DeleteSecrets
	})

	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if err := CheckAvailable(ctx); kindOf(err) != KindLocal {
		t.Fatalf("CheckAvailable: %v", err)
	}

	s, _ := matched(t, fake, opts)
	ctx, cancel = context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if err := s.Finish(ctx); kindOf(err) != KindLocal {
		t.Fatalf("Finish: %v", err)
	}
	if err := s.Close(); err != nil || len(fake.MailboxIDs()) != 0 {
		t.Fatalf("el buzón no se borró: %v", err)
	}
	// Nobody else may store a pairing until the keyring answers.
	ctx, cancel = context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if _, err := config.LockPairing(ctx); !errors.Is(err, config.ErrPairingLocked) {
		t.Fatalf("el bloqueo quedó libre: %v", err)
	}
	close(answer)
	<-deleted
	release, err := config.LockPairing(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	release()
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("se guardó un emparejamiento abandonado: %v", err)
	}
	if _, err := keyring.Get("countersign", "root"); !errors.Is(err, keyring.ErrNotFound) {
		t.Fatalf("quedaron llaves en el llavero: %v", err)
	}
}

// The Worker may confirm and the answer be lost: the mailbox is not forgotten.
func TestCloseCanBeRetried(t *testing.T) {
	fake, opts := setup(t)
	s, _ := matched(t, fake, opts)
	down := true
	var mu sync.Mutex
	fake.SetHook(func(w http.ResponseWriter, _ *http.Request) bool {
		mu.Lock()
		defer mu.Unlock()
		if down {
			w.WriteHeader(http.StatusBadGateway)
		}
		return down
	})
	if err := s.Finish(context.Background()); kindOf(err) != KindNetwork {
		t.Fatalf("Finish: %v", err)
	}
	if err := s.Close(); err == nil {
		t.Fatal("Close no avisó que el buzón sigue vivo")
	}
	mu.Lock()
	down = false
	mu.Unlock()
	if err := s.Close(); err != nil || len(fake.MailboxIDs()) != 0 {
		t.Fatalf("el segundo intento no lo borró: %v", err)
	}
	if err := s.Close(); err != nil {
		t.Fatalf("cerrar de nuevo: %v", err)
	}
}

func TestUnauthorizedMeansExpiredOnlyAtTheEnd(t *testing.T) {
	for _, c := range []struct {
		left time.Duration
		want Kind
	}{{4 * time.Minute, KindNetwork}, {2 * time.Second, KindExpired}} {
		fake, opts := setup(t)
		s, err := Start(context.Background(), opts)
		if err != nil {
			t.Fatal(err)
		}
		s.deadline = time.Now().Add(c.left)
		fake.SetHook(func(w http.ResponseWriter, _ *http.Request) bool {
			w.WriteHeader(http.StatusUnauthorized)
			return true
		})
		if err := s.WaitPhone(context.Background()); kindOf(err) != c.want {
			t.Fatalf("a %v del final: %v", c.left, err)
		}
		if err := s.Close(); err != nil {
			t.Fatalf("un buzón que ya no existe no es un error: %v", err)
		}
	}
}

func TestWorkerURL(t *testing.T) {
	t.Setenv("CSIGN_WORKER_URL", "")
	if WorkerURL() != DefaultURL {
		t.Fatal(WorkerURL())
	}
	t.Setenv("CSIGN_WORKER_URL", " https://mi.example ")
	if WorkerURL() != "https://mi.example" {
		t.Fatal(WorkerURL())
	}
}
