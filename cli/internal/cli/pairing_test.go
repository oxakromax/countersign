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
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/fakeworker"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

func pairingSetup(t *testing.T) (*fakeworker.Fake, *Deps, *mockTerminal, <-chan string) {
	t.Helper()
	keyring.MockInit()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("USERPROFILE", os.Getenv("HOME"))
	fake := fakeworker.New()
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

func parsePairingURI(t *testing.T, uri string) pairing.Payload {
	t.Helper()
	const prefix = "countersign://pair?d="
	if !strings.HasPrefix(uri, prefix) {
		t.Fatalf("URI inesperada: %q", uri)
	}
	raw, err := protocol.UnB64(strings.TrimPrefix(uri, prefix))
	if err != nil {
		t.Fatalf("payload base64: %v", err)
	}
	var p pairing.Payload
	if err := json.Unmarshal(raw, &p); err != nil {
		t.Fatalf("payload JSON: %v", err)
	}
	return p
}

func newPhonePairing(t *testing.T, p pairing.Payload, name string) (*protocol.SimulatedPairing, string, *ecdsa.PrivateKey) {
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
	fake, deps, term, qrCh := pairingSetup(t)
	// Without --url the default Worker is used.
	deps.DefaultURL = fake.URL()
	var changed atomic.Int32
	deps.PairingChanged = func() { changed.Add(1) }
	codeCh := make(chan string, 1)
	codeLineTerminal(term, codeCh)
	done, _, _ := startCLI(t, []string{"emparejar"}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	if p.V != 1 || p.U != fake.URL() || p.M == "" || p.K == "" || p.C == "" {
		t.Fatalf("payload QR inesperado: %+v", p)
	}
	rawPayload, _ := protocol.UnB64(strings.TrimPrefix(uri, "countersign://pair?d="))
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
	if changed.Load() != 1 {
		t.Fatalf("avisos de cambio al agente: %d, quiero 1", changed.Load())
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
		cfg.PhoneSPKI != sp.Offer.SPKI || cfg.PCName != pairing.DeviceName(host) {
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
	if runtime.GOOS != "windows" && st.Mode().Perm() != 0o600 {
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
	rootInKeyring, err := keyring.Get("countersign", "root")
	if err != nil || rootInKeyring != protocol.B64(phonePaired.Root) {
		t.Fatalf("Root no está en el llavero: %q %v", rootInKeyring, err)
	}
	if _, err := keyring.Get("countersign", "pair-secret"); !errors.Is(err, keyring.ErrNotFound) {
		t.Fatalf("se guardó el secreto del QR en el llavero: %v", err)
	}
	users, err := keyring.ListUsers("countersign")
	if err != nil {
		t.Fatal(err)
	}
	for _, user := range users {
		val, err := keyring.Get("countersign", user)
		if err == nil && strings.Contains(val, protocol.B64(secret)) {
			t.Fatalf("el secreto del QR quedó guardado en el llavero (%s)", user)
		}
	}
}

func TestPairingWrongCodeThreeTimes(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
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
	t.Setenv("USERPROFILE", os.Getenv("HOME"))
	keyring.MockInitWithError(errors.New("sin llavero"))
	fake := fakeworker.New()
	defer fake.Close()
	deps := defaultTestDeps()
	term := &mockTerminal{interactive: true}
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
	entries, _ := os.ReadDir(filepath.Join(os.Getenv("HOME"), ".config", "countersign"))
	if len(entries) != 0 {
		t.Fatalf("archivos locales creados con llavero ausente: %v", entries)
	}
}

func TestPairingTooManyMailboxes(t *testing.T) {
	for retryAfter, want := range map[string]string{"": "en un minuto", "60": "en un minuto", "61": "en 2 minutos", "40000": "en 12 horas"} {
		t.Run(want, func(t *testing.T) { testTooManyMailboxes(t, retryAfter, want) })
	}
}

func testTooManyMailboxes(t *testing.T, retryAfter, want string) {
	fake, deps, term, _ := pairingSetup(t)
	fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method != http.MethodPost {
			return false
		}
		w.Header().Set("Retry-After", retryAfter)
		w.WriteHeader(http.StatusTooManyRequests)
		_, _ = w.Write([]byte(`{"error":"rate_limited"}`))
		return true
	})
	res := runCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	if res.code != ExitNetwork || !strings.Contains(res.err, want) {
		t.Fatalf("código %d, err=%q", res.code, res.err)
	}
	if strings.Contains(res.err, "Aviso") {
		t.Fatalf("intentó borrar un buzón que no se creó: %q", res.err)
	}
}

// Another pairing (for example from the desktop app) may finish first: the one
// left behind must not replace its keys.
func TestPairingDoesNotReplaceConcurrentPairing(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	codeCh := make(chan string, 1)
	codeLineTerminal(term, codeCh)
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	p := parsePairingURI(t, awaitQR(t, qrCh))
	sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
	phoneOffer(t, fake, sp, pairToken, p.M)
	paired := phoneFinish(t, fake, sp, pairToken, p.M)
	other := config.Config{Version: 1, URL: fake.URL(), Mailbox: protocol.NewID(), PCPub: protocol.B64(make([]byte, 32)),
		PCName: "pc-falso", PhoneName: "otro celular", PhoneSPKI: sp.Offer.SPKI}
	if err := config.SaveConfig(other); err != nil {
		t.Fatal(err)
	}
	codeCh <- paired.SAS
	res := awaitResult(t, done, 5*time.Second)
	if res.code != ExitUsage {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, ExitUsage, res.err)
	}
	if cfg, err := config.LoadConfig(); err != nil || cfg != other {
		t.Fatalf("se reemplazó el otro emparejamiento: %+v %v", cfg, err)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón sobrante no se borró")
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
		got := pairing.DeviceName(tc.in)
		if got != tc.want {
			t.Errorf("pairing.DeviceName(%q)=%q, quiero %q", tc.in, got, tc.want)
		}
		if !protocol.ValidDeviceName(got) {
			t.Errorf("pairing.DeviceName(%q) no es válido: %q", tc.in, got)
		}
	}
}
