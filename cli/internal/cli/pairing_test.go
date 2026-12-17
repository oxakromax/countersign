package cli

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/fakeworker"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

func pairingSetup(t *testing.T) (*fakeworker.Fake, *Deps, *mockTerminal, <-chan string) {
	t.Helper()
	keyring.MockInit()
	t.Setenv("HOME", t.TempDir())
	fake := fakeworker.New(testEnrollToken)
	t.Cleanup(fake.Close)
	qrCh := make(chan string, 1)
	deps := defaultTestDeps()
	deps.OnQR = func(uri string) { qrCh <- uri }
	term := &mockTerminal{interactive: true}
	return fake, deps, term, qrCh
}

func awaitQR(t *testing.T, ch <-chan string) string {
	t.Helper()
	select {
	case uri := <-ch:
		return uri
	case <-time.After(3 * time.Second):
		t.Fatal("timeout esperando el QR")
		return ""
	}
}

func makePhoneFromPayload(t *testing.T, p pairPayload) (protocol.SimulatedPhone, []byte) {
	t.Helper()
	pairSec, err := protocol.UnB64(p.K)
	if err != nil {
		t.Fatalf("secreto del QR: %v", err)
	}
	keys, err := protocol.DeriveKeys(pairSec, p.M)
	if err != nil {
		t.Fatalf("derivar claves: %v", err)
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	spki, err := x509.MarshalPKIXPublicKey(&key.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	return protocol.SimulatedPhone{Key: key, Keys: keys, Mailbox: p.M}, spki
}

func TestPairingSuccess(t *testing.T) {
	for _, useEnv := range []bool{true, false} {
		name := "token_oculto"
		if useEnv {
			name = "token_entorno"
		}
		t.Run(name, func(t *testing.T) {
			fake, deps, term, qrCh := pairingSetup(t)
			if useEnv {
				t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
			} else {
				deps.Getenv = func(string) string { return "" }
				term.passwords = []string{testEnrollToken}
			}
			term.lines = []string{"si"}
			out, errb := &syncBuffer{}, &syncBuffer{}
			streams := Streams{In: strings.NewReader(""), Out: out, Err: errb, Terminal: term}
			done := make(chan cliResult, 1)
			go func() {
				code := Run([]string{"emparejar", "--url", fake.URL()}, streams, deps)
				done <- cliResult{code: code, out: out.String(), err: errb.String()}
			}()
			uri := awaitQR(t, qrCh)
			p := parsePairingURI(t, uri)
			if p.V != 1 || p.U != fake.URL() || p.M == "" || p.K == "" || p.P == "" || p.N == "" {
				t.Fatalf("payload QR inesperado: %+v", p)
			}
			pairSec, err := protocol.UnB64(p.K)
			if err != nil || len(pairSec) != 32 {
				t.Fatalf("secreto QR inválido")
			}
			pcPubBytes, err := protocol.UnB64(p.P)
			if err != nil || len(pcPubBytes) != ed25519.PublicKeySize {
				t.Fatalf("clave pública PC inválida")
			}
			if _, err := fake.WaitForMailbox(2 * time.Second); err != nil {
				t.Fatal(err)
			}
			phone, spki := makePhoneFromPayload(t, p)
			if err := fake.PairPhone(phone, p.M, "POCO falso"); err != nil {
				t.Fatal(err)
			}
			res := awaitResult(t, done, 5*time.Second)
			if res.code != ExitOK {
				t.Fatalf("código %d, err=%q", res.code, res.err)
			}
			if !strings.Contains(res.out, "POCO falso") {
				t.Fatalf("no mostró el nombre del celular: %q", res.out)
			}
			sas := protocol.SAS(p.M, ed25519.PublicKey(pcPubBytes), spki)
			if !strings.Contains(res.out, sas) {
				t.Fatalf("no mostró el código SAS %s: %q", sas, res.out)
			}
			if strings.Contains(res.out, protocol.B64(pairSec)) {
				t.Fatal("el secreto del emparejamiento apareció en claro en la salida")
			}
			if !fake.MailboxExists(p.M) {
				t.Fatal("el buzón se borró tras emparejar con éxito")
			}
			cfg, err := config.LoadConfig()
			if err != nil {
				t.Fatal(err)
			}
			if cfg.URL != fake.URL() || cfg.Mailbox != p.M || cfg.PhoneName != "POCO falso" || cfg.PCPub != p.P || cfg.PhoneSPKI != protocol.B64(spki) {
				t.Fatalf("configuración inesperada: %+v", cfg)
			}
			cfgPath, err := config.Path()
			if err != nil {
				t.Fatal(err)
			}
			st, err := os.Stat(cfgPath)
			if err != nil {
				t.Fatal(err)
			}
			if st.Mode().Perm() != 0o600 {
				t.Fatalf("permisos de config %o", st.Mode().Perm())
			}
			ident, err := config.LoadIdentity(cfg)
			if err != nil {
				t.Fatal(err)
			}
			rawCfg, _ := os.ReadFile(cfgPath)
			for _, s := range []string{protocol.B64(ident.PairSec), protocol.B64(ident.PCSig.Seed()), ident.PCToken} {
				if strings.Contains(string(rawCfg), s) {
					t.Fatal("secreto guardado en config.json")
				}
			}
			if err := os.RemoveAll(filepath.Dir(cfgPath)); err != nil {
				t.Fatal(err)
			}
			if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
				t.Fatalf("config tras borrar: %v", err)
			}
		})
	}
}

func TestPairingRejectedDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	term.lines = []string{"no"}
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	phone, _ := makePhoneFromPayload(t, p)
	if err := fake.PairPhone(phone, p.M, "POCO falso"); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitDenied {
		t.Fatalf("código %d, quiero %d", res.code, ExitDenied)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras rechazar")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("se guardó configuración tras rechazar: %v", err)
	}
}

func TestPairingBadMACDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	term.lines = []string{"si"}
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	phone, spki := makePhoneFromPayload(t, p)
	badMAC := protocol.B64(make([]byte, 32))
	if err := fake.PutPairingRaw(phone.Keys.PhoneToken, p.M, protocol.B64(spki), "POCO falso", badMAC); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitVerification {
		t.Fatalf("código %d, quiero %d", res.code, ExitVerification)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras MAC inválido")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("se guardó configuración con MAC inválido: %v", err)
	}
}

func TestPairingMalformedResponseDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/pairing") {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("no-es-json"))
			return true
		}
		return false
	})
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitVerification {
		t.Fatalf("código %d, quiero %d", res.code, ExitVerification)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras respuesta malformada")
	}
}

func TestPairingRequiresInteractiveTerminal(t *testing.T) {
	fake, deps, term, _ := pairingSetup(t)
	term.interactive = false
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	res := runCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	if res.code != ExitUsage {
		t.Fatalf("código %d, quiero %d", res.code, ExitUsage)
	}
	if len(fake.MailboxIDs()) != 0 {
		t.Fatal("creó buzón sin terminal interactiva")
	}
}

func TestPairingKeyringUnavailable(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	keyring.MockInitWithError(errors.New("sin llavero"))
	fake := fakeworker.New(testEnrollToken)
	defer fake.Close()
	deps := defaultTestDeps()
	term := &mockTerminal{interactive: true}
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	res := runCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	if res.code != ExitUnpaired {
		t.Fatalf("código %d, quiero %d", res.code, ExitUnpaired)
	}
	if len(fake.MailboxIDs()) != 0 {
		t.Fatal("creó buzón con el llavero ausente")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("config con llavero ausente: %v", err)
	}
	entries, _ := os.ReadDir(filepath.Join(os.Getenv("HOME"), ".config", "vistobueno"))
	if len(entries) != 0 {
		t.Fatalf("archivos locales creados con llavero ausente: %v", entries)
	}
}

func TestPairingAlreadyPaired(t *testing.T) {
	fx := newFixture(t)
	term := &mockTerminal{interactive: true, lines: []string{"si"}}
	res := runCLI(t, []string{"emparejar", "--url", fx.fake.URL()}, term, defaultTestDeps())
	if res.code != ExitUsage {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitUsage, res.err)
	}
	if !strings.Contains(res.err, "desemparejar") {
		t.Fatalf("el error no indica usar desemparejar: %q", res.err)
	}
	if fx.fake.Count(http.MethodPost, "/v1/mailboxes") != 0 {
		t.Fatal("intentó crear un buzón estando ya emparejado")
	}
	if !fx.fake.MailboxExists(fx.mailbox) {
		t.Fatal("el buzón anterior desapareció")
	}
	cfg, err := config.LoadConfig()
	if err != nil || cfg != fx.cfg {
		t.Fatalf("configuración anterior alterada: %+v %v", cfg, err)
	}
	ident, err := config.LoadIdentity(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if string(ident.PairSec) != string(fx.pairSec) || ident.PCToken != fx.pcToken {
		t.Fatal("las llaves anteriores fueron reemplazadas")
	}
}

func TestPairingCtrlCDuringConfirmationDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	term.lineStarted = make(chan struct{}, 1)
	term.lineRelease = make(chan struct{})
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	phone, _ := makePhoneFromPayload(t, p)
	if err := fake.PairPhone(phone, p.M, "POCO falso"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-term.lineStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("no llegó a pedir la confirmación")
	}
	if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 3*time.Second)
	close(term.lineRelease)
	if res.code != 128+int(syscall.SIGINT) {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, 128+int(syscall.SIGINT), res.err)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras Ctrl+C en la confirmación")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("config tras Ctrl+C: %v", err)
	}
}

func TestDefaultPollIntervalIsTwoSeconds(t *testing.T) {
	if got := DefaultDeps().PollInterval; got != 2*time.Second {
		t.Fatalf("PollInterval por omisión %v, quiero 2s", got)
	}
	a := &app{deps: &Deps{}}
	a.fillDefaults()
	if a.deps.PollInterval != 2*time.Second {
		t.Fatalf("PollInterval tras defaults %v, quiero 2s", a.deps.PollInterval)
	}
}

func TestPairingRespects429RetryAfter(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	term.lines = []string{"si"}
	var calls atomic.Int32
	var firstNanos, secondNanos atomic.Int64
	fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method != http.MethodGet || !strings.HasSuffix(r.URL.Path, "/pairing") {
			return false
		}
		switch calls.Add(1) {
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
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	phone, _ := makePhoneFromPayload(t, p)
	if err := fake.PairPhone(phone, p.M, "POCO falso"); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitOK {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	first, second := firstNanos.Load(), secondNanos.Load()
	if first == 0 || second == 0 {
		t.Fatalf("no hubo dos consultas: first=%d second=%d", first, second)
	}
	if elapsed := time.Duration(second - first); elapsed < 900*time.Millisecond {
		t.Fatalf("no respetó Retry-After: esperó %v", elapsed)
	}
	if !fake.MailboxExists(p.M) {
		t.Fatal("el buzón se perdió tras el 429")
	}
}

func TestPairingInterruptedDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 5*time.Second)
	if res.code != 128+int(syscall.SIGTERM) {
		t.Fatalf("código %d, quiero %d", res.code, 128+int(syscall.SIGTERM))
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras interrupción")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("config tras interrupción: %v", err)
	}
}
