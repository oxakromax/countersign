//go:build e2e && linux

// Sincronización de punta a punta: este agente, el Worker real en local y la
// app de verdad (app/test/e2e/vault_e2e.dart). Se ejecuta con scripts/e2e.sh.
package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func TestE2ESync(t *testing.T) {
	url, flutter := os.Getenv("CSIGN_E2E_URL"), os.Getenv("CSIGN_E2E_FLUTTER")
	if url == "" || flutter == "" {
		t.Skip("faltan CSIGN_E2E_URL o CSIGN_E2E_FLUTTER")
	}
	env := os.Environ() // before testEnv changes HOME
	// Las mismas claves de prueba que usa la app.
	var v struct{ Mailbox, Root, PcSigSeed, PcSigPub, Spki, PhoneToken string }
	raw, err := os.ReadFile("../../../protocolo/vectores.json")
	must(t, err)
	must(t, json.Unmarshal(raw, &v))
	root, _ := protocol.UnB64(v.Root)
	seed, _ := protocol.UnB64(v.PcSigSeed)

	_, opts, _ := testEnv(t)
	pcToken, pairToken := protocol.NewID(), protocol.NewID()
	call := func(method, path, token string, body any, want int) {
		t.Helper()
		raw, _ := json.Marshal(body)
		req, err := http.NewRequest(method, url+"/v1/mailboxes"+path, bytes.NewReader(raw))
		must(t, err)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+token)
		res, err := http.DefaultClient.Do(req)
		must(t, err)
		res.Body.Close()
		if res.StatusCode != want {
			t.Fatalf("%s %s: %d", method, path, res.StatusCode)
		}
	}
	type obj = map[string]any
	filler := protocol.B64(make([]byte, 32))
	box := "/" + v.Mailbox
	call("POST", "", "", obj{"mailbox": v.Mailbox, "pcTokenHash": protocol.TokenHash(pcToken), "pairTokenHash": protocol.TokenHash(pairToken)}, 201)
	call("PUT", box+"/pairing", pairToken, obj{"spki": v.Spki, "ephPub": filler, "name": "celular", "mac": filler, "pushToken": ""}, 204)
	call("PUT", box+"/pairing/reveal", pcToken, obj{"sigPub": v.PcSigPub, "ephPub": filler, "nonce": filler, "name": "pc"}, 204)
	call("POST", box+"/pairing/confirm", pcToken, obj{"phoneTokenHash": protocol.TokenHash(v.PhoneToken)}, 204)
	must(t, config.SaveSecrets(root, seed, pcToken))
	must(t, config.SaveConfig(config.Config{Version: 1, URL: url, Mailbox: v.Mailbox,
		PCPub: v.PcSigPub, PhoneName: "celular", PhoneSPKI: v.Spki}))

	srv, err := NewServer(opts)
	must(t, err)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	served := make(chan error, 1)
	go func() { served <- srv.Serve(ctx) }()
	t.Cleanup(func() { cancel(); <-served })
	var c *Client
	eventually(t, "el agente atienda", func() bool { c, err = Dial(ctx); return err == nil })
	must(t, c.CreateVault(ctx, syncPIN))
	must(t, c.Unlock(ctx, syncPIN))
	must(t, c.AddVaultEntry(ctx, "desde-pc", typeSecret, "secreto-falso-e2e-PC"))

	phone := exec.CommandContext(ctx, flutter, "test", "-r", "expanded", "test/e2e/vault_e2e.dart")
	phone.Dir, phone.Env = "../../../app", append(env, "CSIGN_E2E_URL="+url)
	var out bytes.Buffer
	phone.Stdout, phone.Stderr = &out, &out
	must(t, phone.Start())
	ended, failed := make(chan struct{}), error(nil)
	go func() { failed = phone.Wait(); close(ended) }()

	// wait asks for a sync every so often instead of waiting for the next cause.
	wait := func(what string, ok func(map[string]vaultEntryJSON) bool) {
		t.Helper()
		for {
			list, err := srv.vault.entries()
			must(t, err)
			got := map[string]vaultEntryJSON{}
			for _, e := range list {
				got[e.Name] = e
			}
			if ok(got) {
				return
			}
			must(t, c.Sync(ctx))
			select {
			case <-ended:
				if failed != nil {
					t.Fatalf("la app falló antes de que %s: %v\n%s", what, failed, out.String())
				}
			default:
			}
			if !sleepCtx(ctx, 500*time.Millisecond) {
				t.Fatalf("no pasó que %s", what)
			}
		}
	}
	wait("llegara la credencial del celular", func(m map[string]vaultEntryJSON) bool {
		return m["desde-celular"].Value == "secreto-falso-e2e-celular"
	})
	must(t, c.RemoveVaultEntries(ctx, []string{"desde-pc"}))
	wait("se borrara desde el celular", func(m map[string]vaultEntryJSON) bool { return len(m) == 0 })
	<-ended
	if failed != nil {
		t.Fatalf("la app falló: %v\n%s", failed, out.String())
	}
}
