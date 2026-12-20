//go:build e2e

// Prueba conjunta de la CLI real contra el Worker real en local, con un celular simulado.
// Se ejecuta con scripts/e2e.sh.
package cli

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

const e2eSecretA, e2eSecretB = "secreto-falso-e2e-AAAA", "secreto-falso-e2e-AAAA-largo"

type e2ePhone struct {
	t     *testing.T
	p     pairing.Payload
	sim   protocol.SimulatedPhone
	pcPub ed25519.PublicKey
}

func (e *e2ePhone) callToken(method, path, token string, body, out any) int {
	e.t.Helper()
	var rd io.Reader
	if body != nil {
		raw, _ := json.Marshal(body)
		rd = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, e.p.U+"/v1/mailboxes/"+e.p.M+path, rd)
	if err != nil {
		e.t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	if out != nil && res.StatusCode == http.StatusOK {
		if err := json.NewDecoder(res.Body).Decode(out); err != nil {
			e.t.Fatal(err)
		}
	}
	return res.StatusCode
}

func (e *e2ePhone) call(method, path string, body, out any) int {
	e.t.Helper()
	return e.callToken(method, path, e.sim.Keys.PhoneToken, body, out)
}

func (e *e2ePhone) pending() []protocol.Envelope {
	var out struct {
		Requests []protocol.Envelope `json:"requests"`
	}
	if st := e.call("GET", "/requests", nil, &out); st != 200 {
		e.t.Fatalf("listar: %d", st)
	}
	return out.Requests
}

func (e *e2ePhone) next() (protocol.Request, []byte) {
	e.t.Helper()
	for end := time.Now().Add(15 * time.Second); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
		if l := e.pending(); len(l) > 0 {
			r, h, err := protocol.OpenRequest(e.sim.Keys, e.pcPub, e.p.M, l[0], time.Now())
			if err != nil {
				e.t.Fatalf("abrir solicitud: %v", err)
			}
			return r, h
		}
	}
	e.t.Fatal("la solicitud no llegó al celular")
	return protocol.Request{}, nil
}

func (e *e2ePhone) answer(r protocol.Request, res protocol.Response, err error) int {
	if err != nil {
		e.t.Fatal(err)
	}
	return e.call("PUT", "/requests/"+r.ID+"/response", res, nil)
}

func TestE2E(t *testing.T) {
	url := os.Getenv("CSIGN_E2E_URL")
	if url == "" {
		t.Skip("falta CSIGN_E2E_URL")
	}
	keyring.MockInit()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("USERPROFILE", os.Getenv("HOME"))

	uris := make(chan string, 1)
	codeCh := make(chan string, 1)
	term := &mockTerminal{interactive: true}
	codeLineTerminal(term, codeCh)
	deps := DefaultDeps()
	deps.OnQR = func(u string) { uris <- u }
	pair, pairOut, _ := startCLI(t, []string{"emparejar", "--url", url}, term, deps)
	var p pairing.Payload
	select {
	case u := <-uris:
		p = parsePairingURI(t, u)
	case r := <-pair:
		t.Fatalf("emparejar terminó antes: %+v", r)
	}
	secret, _ := protocol.UnB64(p.K)
	commit, _ := protocol.UnB64(p.C)
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	sp, err := protocol.NewSimulatedPairing(p.M, secret, commit, key, "celular-falso")
	if err != nil {
		t.Fatal(err)
	}
	_, pairToken, err := protocol.DerivePairKeys(secret, p.M)
	if err != nil {
		t.Fatal(err)
	}
	ph := &e2ePhone{t: t, p: p}
	if st := ph.callToken("PUT", "/pairing", pairToken, map[string]string{
		"spki": sp.Offer.SPKI, "ephPub": sp.Offer.EphPub, "name": sp.Offer.Name, "mac": sp.Offer.MAC, "pushToken": "",
	}, nil); st != 204 {
		t.Fatalf("emparejar celular: %d", st)
	}
	var reveal protocol.PairReveal
	revealEnd := time.Now().Add(15 * time.Second)
	for {
		st := ph.callToken("GET", "/pairing/reveal", pairToken, nil, &reveal)
		if st == 200 {
			break
		}
		if st != 404 {
			t.Fatalf("revelación: %d", st)
		}
		if time.Now().After(revealEnd) {
			t.Fatal("la revelación no llegó al celular")
		}
		time.Sleep(100 * time.Millisecond)
	}
	paired, err := sp.Finish(reveal)
	if err != nil {
		t.Fatal(err)
	}
	keys, err := protocol.DeriveKeys(paired.Root, p.M)
	if err != nil {
		t.Fatal(err)
	}
	pub, err := protocol.UnB64(reveal.SigPub)
	if err != nil {
		t.Fatal(err)
	}
	ph.pcPub = ed25519.PublicKey(pub)
	ph.sim = protocol.SimulatedPhone{Key: key, Keys: keys, Mailbox: p.M}
	codeCh <- spacedCode(paired.SAS)
	if r := awaitResult(t, pair, 20*time.Second); r.code != 0 {
		t.Fatalf("emparejar: %+v", r)
	}
	if strings.Contains(pairOut.String(), paired.SAS) {
		t.Fatal("el PC imprimió su código SAS")
	}
	if !strings.Contains(pairOut.String(), "celular-falso") {
		t.Fatal("la CLI no mostró el nombre del celular")
	}

	start := func(args ...string) <-chan cliResult {
		ch, _, _ := startCLI(t, args, nil, DefaultDeps())
		return ch
	}
	check := func(name string, r cliResult, code int, want ...string) {
		t.Helper()
		if r.code != code {
			t.Fatalf("%s: código %d, se esperaba %d: %+v", name, r.code, code, r)
		}
		for _, w := range want {
			if !strings.Contains(r.out, w) {
				t.Fatalf("%s: falta %q en %q", name, w, r.out)
			}
		}
		assertNoSecret(t, name, r.out+r.err, []byte(e2eSecretA))
	}

	// Varios campos, en orden, con credencial sugerida y código de salida del comando.
	ch := start("pedir", "--motivo", "prueba ñ", "--env", "CLAVE_A=@clave-a", "--texto", "REGION", "--stdin", "--etiqueta", "CLAVE_A=Clave A", "--",
		"sh", "-c", `printf '%s|%s|' "$CLAVE_A" "$REGION"; cat; [ "$CLAVE_A" = `+e2eSecretA+` ] && exit 7`)
	r, h := ph.next()
	if len(r.Inputs) != 3 || r.Inputs[0].Saved != "clave-a" || r.Inputs[0].Label != "Clave A" || r.Reason != "prueba ñ" || !strings.HasSuffix(r.Command[0], "/sh") {
		t.Fatalf("solicitud inesperada: %+v", r)
	}
	res, err := ph.sim.Approve(r, h, []string{e2eSecretA, "sa-east-1", e2eSecretB}, time.Now())
	if st := ph.answer(r, res, err); st != 204 {
		t.Fatalf("responder: %d", st)
	}
	got := awaitResult(t, ch, 10*time.Second)
	check("pedir", got, 7, "[oculto]|sa-east-1|[oculto]")
	if strings.Contains(got.out, "-largo") {
		t.Fatal("se filtró el final del secreto largo")
	}
	if st := ph.answer(r, res, nil); st != 404 {
		t.Fatalf("respuesta repetida tras la entrega: %d", st)
	}

	// Respuesta tardía: la espera larga despierta al llegar.
	ch = start("aprobar", "--motivo", "espera", "--", "echo", "listo")
	r, h = ph.next()
	time.Sleep(3 * time.Second)
	res, err = ph.sim.Approve(r, h, nil, time.Now())
	t0 := time.Now()
	ph.answer(r, res, err)
	check("aprobar", awaitResult(t, ch, 10*time.Second), 0, "listo")
	if d := time.Since(t0); d > 2*time.Second {
		t.Fatalf("la CLI tardó %s en enterarse", d)
	}

	// Rechazo, sin ejecutar.
	mark := t.TempDir() + "/no"
	ch = start("aprobar", "--motivo", "no", "--", "touch", mark)
	r, h = ph.next()
	res, err = ph.sim.Deny(r, h, time.Now())
	ph.answer(r, res, err)
	check("rechazar", awaitResult(t, ch, 10*time.Second), ExitDenied)

	// Aprobación firmada por otra llave.
	ch = start("aprobar", "--motivo", "firma ajena", "--", "touch", mark)
	r, h = ph.next()
	other := ph.sim
	other.Key, _ = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	res, err = other.Approve(r, h, nil, time.Now())
	ph.answer(r, res, err)
	check("firma ajena", awaitResult(t, ch, 10*time.Second), ExitVerification)
	if _, err := os.Stat(mark); err == nil {
		t.Fatal("se ejecutó un comando sin aprobación válida")
	}

	// Pregunta y permiso sin comando.
	ch = start("preguntar", "--motivo", "dato", "--texto", "RAMA")
	r, h = ph.next()
	if len(r.Command) != 0 {
		t.Fatalf("preguntar llevó comando: %v", r.Command)
	}
	res, err = ph.sim.Approve(r, h, []string{"ma\"in"}, time.Now())
	ph.answer(r, res, err)
	check("preguntar", awaitResult(t, ch, 10*time.Second), 0, `{"RAMA":"ma\"in"}`)

	// Vencimiento real (30 s es el mínimo) y limpieza.
	ch = start("aprobar", "--motivo", "vence", "--vence", "30s")
	ph.next()
	check("vencer", awaitResult(t, ch, 40*time.Second), ExitExpired)
	if l := ph.pending(); len(l) != 0 {
		t.Fatalf("quedaron pendientes: %d", len(l))
	}

	if r := runCLI(t, []string{"desemparejar"}, nil, DefaultDeps()); r.code != 0 {
		t.Fatalf("desemparejar: %+v", r)
	}
	if st := ph.call("GET", "/requests", nil, nil); st != 401 {
		t.Fatalf("el buzón sigue vivo: %d", st)
	}
}
