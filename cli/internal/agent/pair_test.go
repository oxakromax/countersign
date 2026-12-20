//go:build linux

package agent

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/zalando/go-keyring"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/fakeworker"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

// pairClient plays the desktop app over a raw `pair` connection.
type pairClient struct {
	t    *testing.T
	conn net.Conn
	r    *bufio.Reader
}

func pairServer(t *testing.T) (*fakeworker.Fake, string) {
	t.Helper()
	_, opts, _ := testEnv(t)
	fake := fakeworker.New()
	t.Cleanup(fake.Close)
	opts.StartPairing = func(ctx context.Context) (*pairing.Session, error) {
		client, err := worker.NewClient(fake.URL(), worker.Options{RetryBase: time.Millisecond})
		if err != nil {
			return nil, err
		}
		return pairing.Start(ctx, pairing.Options{
			URL: fake.URL(), Client: client, Hostname: "pc-falso", PollInterval: 5 * time.Millisecond,
		})
	}
	_, cancel, done := startServer(t, opts)
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return fake, filepath.Join(opts.RuntimeDir, "agente.sock")
}

func dialPair(t *testing.T, sock string) *pairClient {
	t.Helper()
	conn, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	c := &pairClient{t: t, conn: conn, r: bufio.NewReader(conn)}
	c.send(`{"op":"pair"}`)
	return c
}

func (c *pairClient) send(line string) {
	c.t.Helper()
	if _, err := c.conn.Write([]byte(line + "\n")); err != nil {
		c.t.Fatal(err)
	}
}

func (c *pairClient) response() rpcResponse {
	c.t.Helper()
	line, err := c.r.ReadBytes('\n')
	if err != nil {
		c.t.Fatal(err)
	}
	var resp rpcResponse
	if err := json.Unmarshal(line, &resp); err != nil {
		c.t.Fatal(err)
	}
	return resp
}

func (c *pairClient) progress(state string) PairingProgress {
	c.t.Helper()
	line, err := c.r.ReadBytes('\n')
	if err != nil {
		c.t.Fatal(err)
	}
	var ev Event
	if err := json.Unmarshal(line, &ev); err != nil || ev.Event != "pair" || ev.Pair == nil {
		c.t.Fatalf("evento inesperado: %s", line)
	}
	if ev.Pair.State != state {
		c.t.Fatalf("estado %+v, quiero %q", ev.Pair, state)
	}
	return *ev.Pair
}

func (c *pairClient) startedQR() pairing.Payload {
	c.t.Helper()
	if resp := c.response(); !resp.OK {
		c.t.Fatalf("el agente rechazó emparejar: %q", resp.Error)
	}
	qr := c.progress("qr")
	if exp, err := time.Parse(time.RFC3339, qr.Expires); err != nil || time.Until(exp) > 5*time.Minute+time.Second {
		c.t.Fatalf("vencimiento inesperado: %q %v", qr.Expires, err)
	}
	raw, err := protocol.UnB64(strings.TrimPrefix(qr.URI, "countersign://pair?d="))
	if err != nil {
		c.t.Fatal(err)
	}
	var p pairing.Payload
	if err := json.Unmarshal(raw, &p); err != nil {
		c.t.Fatal(err)
	}
	return p
}

// phoneScans plays the phone and returns the code it would show.
func phoneScans(t *testing.T, fake *fakeworker.Fake, p pairing.Payload) protocol.Paired {
	t.Helper()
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
	reveal, err := fake.WaitForReveal(pairToken, p.M, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	paired, err := sp.Finish(reveal)
	if err != nil {
		t.Fatal(err)
	}
	return paired
}

func wrongCode(right string) string {
	if right == "000000" {
		return "111111"
	}
	return "000000"
}

func assertNotPaired(t *testing.T, fake *fakeworker.Fake, mailbox string) {
	t.Helper()
	if !fake.WaitForMailboxDeleted(mailbox, 3*time.Second) {
		t.Fatal("el buzón no se borró")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("quedó una configuración guardada: %v", err)
	}
}

func TestPairFromDesktop(t *testing.T) {
	fake, sock := pairServer(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	events, err := c.Watch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if ev := <-events; ev.Status == nil || ev.Status.Paired || ev.Status.Phone != "" {
		t.Fatalf("estado inicial inesperado: %+v", ev)
	}

	app := dialPair(t, sock)
	p := app.startedQR()
	if p.U != fake.URL() {
		t.Fatalf("URL del QR %q", p.U)
	}
	paired := phoneScans(t, fake, p)
	if got := app.progress("code"); got.Phone != "POCO falso" || got.Left != 3 {
		t.Fatalf("primer pedido de código: %+v", got)
	}
	app.send(`{"op":"pair_code","value":"` + wrongCode(paired.SAS) + `"}`)
	if got := app.progress("code"); got.Left != 2 {
		t.Fatalf("intentos restantes: %+v", got)
	}
	app.send(`{"op":"pair_code","value":"` + paired.SAS[:3] + " " + paired.SAS[3:] + `"}`)
	if got := app.progress("done"); got.Phone != "POCO falso" {
		t.Fatalf("final inesperado: %+v", got)
	}

	cfg, err := config.LoadConfig()
	if err != nil || cfg.Mailbox != p.M || cfg.URL != fake.URL() {
		t.Fatalf("configuración: %+v %v", cfg, err)
	}
	ident, err := config.LoadIdentity(cfg)
	if err != nil || string(ident.Root) != string(paired.Root) {
		t.Fatalf("la raíz guardada no coincide: %v", err)
	}
	if !fake.MailboxExists(p.M) {
		t.Fatal("se borró el buzón emparejado")
	}

	// The watch connection learns the phone, never the QR or the code.
	deadline := time.After(3 * time.Second)
	for {
		select {
		case ev := <-events:
			raw, _ := json.Marshal(ev)
			if ev.Pair != nil || strings.Contains(string(raw), p.K) || strings.Contains(string(raw), paired.SAS) {
				t.Fatalf("watch recibió datos del emparejamiento: %s", raw)
			}
			if ev.Status != nil && ev.Status.Paired && ev.Status.Phone == "POCO falso" {
				return
			}
		case <-deadline:
			t.Fatal("watch no avisó el emparejamiento")
		}
	}
}

func TestPairWrongCodes(t *testing.T) {
	fake, sock := pairServer(t)
	app := dialPair(t, sock)
	p := app.startedQR()
	paired := phoneScans(t, fake, p)
	for left := 3; left > 0; left-- {
		if got := app.progress("code"); got.Left != left {
			t.Fatalf("intentos restantes %d, quiero %d", got.Left, left)
		}
		app.send(`{"op":"pair_code","value":"` + wrongCode(paired.SAS) + `"}`)
	}
	if got := app.progress("failed"); got.Reason != "denied" {
		t.Fatalf("final inesperado: %+v", got)
	}
	assertNotPaired(t, fake, p.M)
	// The mailbox is gone before the last event: it can start again at once.
	dialPair(t, sock).startedQR()
}

func TestPairCanceledByClosingOrGarbage(t *testing.T) {
	for _, stage := range []string{"qr", "code", "garbage"} {
		t.Run(stage, func(t *testing.T) {
			fake, sock := pairServer(t)
			app := dialPair(t, sock)
			p := app.startedQR()
			if stage == "code" {
				phoneScans(t, fake, p)
				app.progress("code")
			}
			if stage == "garbage" {
				app.send(`{"op":"status"}`)
			} else {
				_ = app.conn.Close()
			}
			assertNotPaired(t, fake, p.M)
		})
	}
}

func TestPairOnlyOneAtATime(t *testing.T) {
	fake, sock := pairServer(t)
	first := dialPair(t, sock)
	p := first.startedQR()
	if resp := dialPair(t, sock).response(); resp.OK || resp.Error != "pair_busy" {
		t.Fatalf("segunda conexión: %+v", resp)
	}
	if !fake.MailboxExists(p.M) {
		t.Fatal("la segunda conexión cortó la primera")
	}
}

func TestPairRefusedBeforeCreatingMailbox(t *testing.T) {
	t.Run("paired", func(t *testing.T) {
		fake, sock := pairServer(t)
		cfg := config.Config{Version: 1, URL: fake.URL(), Mailbox: protocol.NewID(), PCPub: protocol.B64(make([]byte, 32)),
			PCName: "pc-falso", PhoneName: "otro celular", PhoneSPKI: protocol.B64(make([]byte, 91))}
		if err := config.SaveConfig(cfg); err != nil {
			t.Fatal(err)
		}
		if resp := dialPair(t, sock).response(); resp.OK || resp.Error != "paired" {
			t.Fatalf("respuesta: %+v", resp)
		}
		if n := len(fake.MailboxIDs()); n != 0 {
			t.Fatalf("buzones creados: %d", n)
		}
	})
	t.Run("keyring", func(t *testing.T) {
		fake, sock := pairServer(t)
		keyring.MockInitWithError(errors.New("sin llavero"))
		if resp := dialPair(t, sock).response(); resp.OK || resp.Error != "keyring" {
			t.Fatalf("respuesta: %+v", resp)
		}
		if n := len(fake.MailboxIDs()); n != 0 {
			t.Fatalf("buzones creados: %d", n)
		}
	})
}
