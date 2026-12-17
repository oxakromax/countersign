package cli

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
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

func parsePairingURI(t *testing.T, uri string) pairPayload {
	t.Helper()
	const prefix = "vistobueno://pair?d="
	if !strings.HasPrefix(uri, prefix) {
		t.Fatalf("URI inesperada: %q", uri)
	}
	raw, err := protocol.UnB64(strings.TrimPrefix(uri, prefix))
	if err != nil {
		t.Fatalf("payload base64: %v", err)
	}
	var p pairPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		t.Fatalf("payload JSON: %v", err)
	}
	return p
}

func newPhonePairing(t *testing.T, p pairPayload, name string) (*protocol.SimulatedPairing, string, *ecdsa.PrivateKey) {
	t.Helper()
	secret, err := protocol.UnB64(p.K)
	if err != nil || len(secret) != 32 {
		t.Fatalf("secreto del QR inválido")
	}
	commit, err := protocol.UnB64(p.C)
	if err != nil || len(commit) != 32 {
		t.Fatalf("compromiso del QR inválido")
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sp, err := protocol.NewSimulatedPairing(p.M, secret, commit, key, name)
	if err != nil {
		t.Fatal(err)
	}
	_, pairToken, err := protocol.DerivePairKeys(secret, p.M)
	if err != nil {
		t.Fatal(err)
	}
	return sp, pairToken, key
}

func phoneOffer(t *testing.T, fake *fakeworker.Fake, sp *protocol.SimulatedPairing, pairToken, mailbox string) {
	t.Helper()
	status, err := fake.PutOfferRaw(pairToken, mailbox, sp.Offer)
	if err != nil || status != http.StatusNoContent {
		t.Fatalf("oferta del celular: HTTP %d %v", status, err)
	}
}

func phoneFinish(t *testing.T, fake *fakeworker.Fake, sp *protocol.SimulatedPairing, pairToken, mailbox string) protocol.Paired {
	t.Helper()
	reveal, err := fake.WaitForReveal(pairToken, mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	paired, err := sp.Finish(reveal)
	if err != nil {
		t.Fatal(err)
	}
	return paired
}

func spacedCode(s string) string {
	return strings.Join(strings.Split(s, ""), " ")
}

func codeLineTerminal(term *mockTerminal, codeCh chan string) {
	term.lineFn = func(ctx context.Context, _ string) (string, error) {
		select {
		case code := <-codeCh:
			return code, nil
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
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
			codeCh := make(chan string, 1)
			codeLineTerminal(term, codeCh)
			done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
			uri := awaitQR(t, qrCh)
			p := parsePairingURI(t, uri)
			if p.V != 1 || p.U != fake.URL() || p.M == "" || p.K == "" || p.C == "" {
				t.Fatalf("payload QR inesperado: %+v", p)
			}
			rawPayload, _ := protocol.UnB64(strings.TrimPrefix(uri, "vistobueno://pair?d="))
			var keysMap map[string]any
			if err := json.Unmarshal(rawPayload, &keysMap); err != nil || len(keysMap) != 5 {
				t.Fatalf("payload QR debe tener v,u,m,k,c: %v %v", keysMap, err)
			}
			secret, _ := protocol.UnB64(p.K)
			sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
			phoneOffer(t, fake, sp, pairToken, p.M)
			phonePaired := phoneFinish(t, fake, sp, pairToken, p.M)
			codeCh <- spacedCode(phonePaired.SAS)
			res := awaitResult(t, done, 5*time.Second)
			if res.code != ExitOK {
				t.Fatalf("código %d, err=%q", res.code, res.err)
			}
			if !strings.Contains(res.out, "POCO falso") {
				t.Fatalf("no mostró el nombre del celular: %q", res.out)
			}
			assertNoSecret(t, "stdout SAS", res.out, []byte(phonePaired.SAS))
			assertNoSecret(t, "stderr SAS", res.err, []byte(phonePaired.SAS))
			assertNoSecret(t, "salida secreto QR", res.out+res.err, []byte(protocol.B64(secret)))
			if !fake.MailboxExists(p.M) {
				t.Fatal("el buzón se borró tras emparejar con éxito")
			}
			cfg, err := config.LoadConfig()
			if err != nil {
				t.Fatal(err)
			}
			host, _ := os.Hostname()
			if cfg.URL != fake.URL() || cfg.Mailbox != p.M || cfg.PhoneName != "POCO falso" ||
				cfg.PhoneSPKI != sp.Offer.SPKI || cfg.PCName != adaptDeviceName(host) {
				t.Fatalf("configuración inesperada: %+v", cfg)
			}
			if !protocol.ValidDeviceName(cfg.PCName) || !protocol.ValidDeviceName(cfg.PhoneName) {
				t.Fatalf("nombre de dispositivo inválido en config: %+v", cfg)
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
			if string(ident.Root) != string(phonePaired.Root) {
				t.Fatal("la raíz guardada no coincide con la del celular")
			}
			rawCfg, _ := os.ReadFile(cfgPath)
			for _, s := range []string{protocol.B64(ident.Root), protocol.B64(ident.PCSig.Seed()), ident.PCToken, protocol.B64(secret)} {
				if strings.Contains(string(rawCfg), s) {
					t.Fatal("secreto guardado en config.json")
				}
			}
			rootInKeyring, err := keyring.Get("vistobueno", "root")
			if err != nil || rootInKeyring != protocol.B64(phonePaired.Root) {
				t.Fatalf("Root no está en el llavero: %q %v", rootInKeyring, err)
			}
			if _, err := keyring.Get("vistobueno", "pair-secret"); !errors.Is(err, keyring.ErrNotFound) {
				t.Fatalf("se guardó el secreto del QR en el llavero: %v", err)
			}
			users, err := keyring.ListUsers("vistobueno")
			if err != nil {
				t.Fatal(err)
			}
			for _, user := range users {
				val, err := keyring.Get("vistobueno", user)
				if err == nil && strings.Contains(val, protocol.B64(secret)) {
					t.Fatalf("el secreto del QR quedó guardado en el llavero (%s)", user)
				}
			}
		})
	}
}

func TestPairingWrongCodeThreeTimes(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	codeCh := make(chan string, 3)
	codeLineTerminal(term, codeCh)
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
	phoneOffer(t, fake, sp, pairToken, p.M)
	phonePaired := phoneFinish(t, fake, sp, pairToken, p.M)
	wrong := []string{"000000", "111111", "222222", "333333"}
	sent := 0
	for _, code := range wrong {
		if code != phonePaired.SAS && sent < 3 {
			codeCh <- code
			sent++
		}
	}
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitDenied {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitDenied, res.err)
	}
	assertNoSecret(t, "stdout SAS", res.out, []byte(phonePaired.SAS))
	assertNoSecret(t, "stderr SAS", res.err, []byte(phonePaired.SAS))
	if !strings.Contains(res.err, "incorrecto") {
		t.Fatalf("no informó códigos incorrectos: %q", res.err)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras tres códigos incorrectos")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("se guardó configuración tras códigos incorrectos: %v", err)
	}
}

func TestPairingOfferChangedByWorker(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
	altered := sp.Offer
	altered.MAC = protocol.B64(make([]byte, 32))
	// La CLI no recibe nada hasta que el celular subió su oferta: si no, podría
	// detectar la alteración y borrar el buzón antes de esa subida.
	offered := make(chan struct{})
	fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/pairing") {
			<-offered
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(altered)
			return true
		}
		return false
	})
	phoneOffer(t, fake, sp, pairToken, p.M)
	close(offered)
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitVerification {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitVerification, res.err)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras oferta alterada")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("se guardó configuración con oferta alterada: %v", err)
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
	if string(ident.Root) != string(fx.root) || ident.PCToken != fx.pcToken {
		t.Fatal("las llaves anteriores fueron reemplazadas")
	}
}

func TestPairingCtrlCDuringCodePromptDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("VB_ENROLL_TOKEN", testEnrollToken)
	lineStarted := make(chan struct{}, 1)
	term.lineFn = func(ctx context.Context, _ string) (string, error) {
		select {
		case lineStarted <- struct{}{}:
		default:
		}
		<-ctx.Done()
		return "", ctx.Err()
	}
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
	phoneOffer(t, fake, sp, pairToken, p.M)
	phoneFinish(t, fake, sp, pairToken, p.M)
	select {
	case <-lineStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("no llegó a pedir el código")
	}
	if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 3*time.Second)
	if res.code != 128+int(syscall.SIGINT) {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, 128+int(syscall.SIGINT), res.err)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras Ctrl+C en el código")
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
	codeCh := make(chan string, 1)
	codeLineTerminal(term, codeCh)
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
	sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
	phoneOffer(t, fake, sp, pairToken, p.M)
	phonePaired := phoneFinish(t, fake, sp, pairToken, p.M)
	codeCh <- phonePaired.SAS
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

func TestAdaptDeviceName(t *testing.T) {
	cases := []struct{ in, want string }{
		{"", "PC"},
		{"   ", "PC"},
		{"\x1b\n\t", "PC"},
		{"pc\nde prueba\t", "pcde prueba"},
		{strings.Repeat("ñ", 70), strings.Repeat("ñ", 64)},
		{"  pc-oxa  ", "pc-oxa"},
	}
	for _, tc := range cases {
		got := adaptDeviceName(tc.in)
		if got != tc.want {
			t.Errorf("adaptDeviceName(%q)=%q, quiero %q", tc.in, got, tc.want)
		}
		if !protocol.ValidDeviceName(got) {
			t.Errorf("adaptDeviceName(%q) no es válido: %q", tc.in, got)
		}
	}
}
