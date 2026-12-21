//go:build linux

package agent

import (
	"bytes"
	"context"
	"crypto/x509"
	"encoding/json"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/fakeworker"
	"github.com/oxakromax/countersign/cli/internal/protocol"
)

// sendCatalog posts a phone message that only carries its catalog: no values,
// no fingerprint, as the phone does when its list changes.
func (p *syncPhone) sendCatalog(cat []protocol.CatalogEntry) {
	p.t.Helper()
	p.seq++
	m, err := p.sim.SealSyncCatalog(p.seq, p.ack, p.key.PublicKey().Bytes(), p.pcKey, nil, cat, false)
	if err != nil {
		p.t.Fatal(err)
	}
	if _, status, err := p.fake.PhoneSync(p.sim.Keys.PhoneToken, p.sim.Mailbox, p.ack, &m); err != nil || status != 200 {
		p.t.Fatal(status, err)
	}
}

func (r *syncRig) catalog(t *testing.T) PhoneCatalog {
	t.Helper()
	c, err := r.client.Catalog(context.Background())
	must(t, err)
	return c
}

func entry(name, typ string, auto int64) protocol.CatalogEntry {
	return protocol.CatalogEntry{Name: name, Type: typ, Auto: auto}
}

func TestCatalogArrivesThroughTheAgent(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	if _, err := r.client.Catalog(ctx); err != ErrUnavailable {
		t.Fatal("con la bóveda cerrada no debe responder:", err)
	}
	must(t, r.client.Unlock(ctx, syncPIN))
	if c := r.catalog(t); c.Active || c.Received || len(c.Entries) != 0 {
		t.Fatalf("antes de activar: %+v", c)
	}
	r.phone.receive()
	r.phone.send(true) // accepts the sync, no catalog (an old app)
	must(t, r.client.Sync(ctx))
	eventually(t, "quede activa", func() bool { return r.catalog(t).Active })
	if c := r.catalog(t); c.Received {
		t.Fatalf("una app vieja no manda lista: %+v", c)
	}

	want := []protocol.CatalogEntry{entry("bw_pass", typeSecret, 1798466400000), entry("usuario", typeText, protocol.CatalogAutoForever)}
	r.phone.sendCatalog(want)
	must(t, r.client.Sync(ctx))
	eventually(t, "llegue la lista", func() bool { return r.catalog(t).Received })
	if c := r.catalog(t); !c.Active || !reflect.DeepEqual(c.Entries, want) {
		t.Fatalf("%+v", c)
	}
	// An empty list is still a list: the phone has nothing.
	r.phone.sendCatalog([]protocol.CatalogEntry{})
	must(t, r.client.Sync(ctx))
	eventually(t, "la lista quede vacía", func() bool { c := r.catalog(t); return c.Received && len(c.Entries) == 0 })

	// It is kept inside the encrypted vault, not in the clear.
	raw, err := os.ReadFile(r.srv.vaultPath)
	must(t, err)
	if bytes.Contains(raw, []byte("bw_pass")) {
		t.Fatal("la lista quedó en claro en el disco")
	}
	// And it goes away with the vault being locked.
	must(t, r.client.Lock(ctx))
	if _, err := r.client.Catalog(ctx); err != ErrUnavailable {
		t.Fatal(err)
	}
}

// receive keeps only a list that is newer, from the phone that is trusted.
func TestReceiveStoresOnlyTrustedNewerCatalogs(t *testing.T) {
	testEnv(t)
	fake := fakeworker.New()
	t.Cleanup(fake.Close)
	p := pairSync(t, fake)
	spki, err := x509.MarshalPKIXPublicKey(&p.sim.Key.PublicKey)
	must(t, err)
	var d vaultData
	must(t, d.startSync(p.sim.Mailbox))
	d.Sync.Phone = p.key.PublicKey().Bytes()
	own := d.Sync.key().PublicKey().Bytes()
	seal := func(seq int64, key, to []byte, cat []protocol.CatalogEntry, sign bool) protocol.SyncMessage {
		m, err := p.sim.SealSyncCatalog(seq, 0, key, to, nil, cat, sign)
		must(t, err)
		return m
	}
	phoneKey := p.key.PublicKey().Bytes()
	one := []protocol.CatalogEntry{entry("a", typeSecret, 0)}
	two := []protocol.CatalogEntry{entry("a", typeSecret, -1), entry("b", typeText, 0)}

	if !d.receive(p.sim.Keys, spki, seal(5, phoneKey, own, one, false)) || !reflect.DeepEqual(d.Sync.Catalog, one) || d.Sync.CatalogSeq != 5 {
		t.Fatal("no guardó la primera lista", d.Sync)
	}
	if !d.receive(p.sim.Keys, spki, seal(6, phoneKey, own, two, false)) || !reflect.DeepEqual(d.Sync.Catalog, two) || d.Sync.CatalogSeq != 6 {
		t.Fatal("no reemplazó por la más nueva", d.Sync)
	}
	// An older or repeated message does not bring the old list back.
	for _, seq := range []int64{5, 6} {
		if d.receive(p.sim.Keys, spki, seal(seq, phoneKey, own, one, false)) || !reflect.DeepEqual(d.Sync.Catalog, two) || d.Sync.CatalogSeq != 6 {
			t.Fatalf("aceptó una lista que no es más nueva (%d): %+v", seq, d.Sync)
		}
	}
	// A message without a list (an old app) keeps the one we have.
	if !d.receive(p.sim.Keys, spki, seal(7, phoneKey, own, nil, false)) || !reflect.DeepEqual(d.Sync.Catalog, two) || d.Sync.CatalogSeq != 6 {
		t.Fatal("un mensaje sin lista debe conservar la anterior", d.Sync)
	}
	// Not for this vault: another key as recipient.
	if d.receive(p.sim.Keys, spki, seal(8, phoneKey, newX25519(t).PublicKey().Bytes(), one, false)) || !reflect.DeepEqual(d.Sync.Catalog, two) {
		t.Fatal("aceptó una lista dirigida a otra bóveda")
	}
	// From a key nobody accepted with the fingerprint.
	if d.receive(p.sim.Keys, spki, seal(9, newX25519(t).PublicKey().Bytes(), own, one, false)) || !reflect.DeepEqual(d.Sync.Catalog, two) {
		t.Fatal("aceptó una lista de una clave sin huella")
	}
	// A new key, accepted with the fingerprint, starts its own list.
	other := newX25519(t).PublicKey().Bytes()
	if !d.receive(p.sim.Keys, spki, seal(10, other, own, nil, true)) || d.Sync.Catalog != nil || d.Sync.CatalogSeq != 0 {
		t.Fatal("con otra clave debía olvidar la lista vieja", d.Sync)
	}
	if !d.receive(p.sim.Keys, spki, seal(11, other, own, one, false)) || !reflect.DeepEqual(d.Sync.Catalog, one) {
		t.Fatal("no guardó la lista de la clave nueva", d.Sync)
	}
	// Survives the vault being written and read back.
	raw, err := json.Marshal(d)
	must(t, err)
	var back vaultData
	must(t, json.Unmarshal(raw, &back))
	if !reflect.DeepEqual(back.Sync.Catalog, one) || back.Sync.CatalogSeq != 11 {
		t.Fatal("la lista no se guardó con la bóveda", back.Sync)
	}
}

func TestMergeCredentials(t *testing.T) {
	now := time.UnixMilli(1_800_000_000_000)
	pc := []VaultEntry{{Name: "prospecta-dev", Type: typeSecret}, {Name: "mismo", Type: typeText}, {Name: "bw_pass", Type: typeSecret}}
	phone := PhoneCatalog{Active: true, Received: true, Entries: []protocol.CatalogEntry{
		entry("bw_pass", typeSecret, now.UnixMilli()+3_600_000),
		entry("github-user", typeText, 0),
		entry("mismo", typeSecret, protocol.CatalogAutoForever),
		entry("vencida", typeSecret, now.UnixMilli()-1),
		entry("justo", typeSecret, now.UnixMilli()),
	}}
	got := mergeCredentials(pc, phone, now)
	want := []credentialInfo{
		{Name: "bw_pass", Type: typeSecret, PC: true, Phone: true, Auto: now.UnixMilli() + 3_600_000},
		{Name: "github-user", Type: typeText, Phone: true},
		{Name: "justo", Type: typeSecret, Phone: true},
		{Name: "mismo", Type: typeText, PC: true, Phone: true, Auto: -1},
		{Name: "prospecta-dev", Type: typeSecret, PC: true},
		{Name: "vencida", Type: typeSecret, Phone: true},
	}
	for i := range got {
		got[i].pcType, got[i].phoneType = "", ""
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("\n%+v\n%+v", got, want)
	}
	mismo := mergeCredentials(pc, phone, now)[3]
	if s := describeCredential(mismo, time.UTC); s != "texto en el PC, secreto en el celular, en este PC y en el celular, automática, sin vencimiento" {
		t.Fatal(s)
	}
}

func TestRunCredenciales(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	var out, errOut bytes.Buffer
	run := func(args ...string) int {
		out.Reset()
		errOut.Reset()
		return RunCredenciales(ctx, args, strings.NewReader(""), &out, &errOut)
	}
	nothing := func(what string) {
		t.Helper()
		if out.Len() != 0 {
			t.Fatalf("%s: no debe imprimir nada en stdout: %q", what, out.String())
		}
	}

	if code := run(); code != 1 || !strings.Contains(errOut.String(), "bóveda del escritorio está cerrada") ||
		!strings.Contains(errOut.String(), "csign agente desbloquear") {
		t.Fatalf("cerrada: %d %q", code, errOut.String())
	}
	nothing("cerrada")
	must(t, r.client.Unlock(ctx, syncPIN))
	must(t, r.client.AddVaultEntry(ctx, "prospecta-dev", typeSecret, "valor-secreto-del-pc"))
	must(t, r.client.AddVaultEntry(ctx, "bw_pass", typeSecret, "otro-valor-secreto"))
	if code := run(); code != 1 || !strings.Contains(errOut.String(), "aún no está activa") {
		t.Fatalf("sin activar: %d %q", code, errOut.String())
	}
	nothing("sin activar")
	if code := run("--json"); code != 1 {
		t.Fatal("con --json también debe fallar sin lista:", code)
	}
	nothing("sin activar, json")

	r.phone.receive()
	r.phone.send(true)
	must(t, r.client.Sync(ctx))
	eventually(t, "quede activa", func() bool { return r.catalog(t).Active })
	if code := run(); code != 1 || !strings.Contains(errOut.String(), "aún no envía su lista") {
		t.Fatalf("sin lista: %d %q", code, errOut.String())
	}
	nothing("sin lista")

	soon := time.Now().Add(48 * time.Hour).UnixMilli()
	r.phone.sendCatalog([]protocol.CatalogEntry{
		entry("bw_pass", typeSecret, soon),
		entry("github-user", typeText, 0),
		entry("siempre", typeSecret, protocol.CatalogAutoForever),
		entry("vencida", typeSecret, time.Now().Add(-time.Hour).UnixMilli()),
	})
	must(t, r.client.Sync(ctx))
	eventually(t, "llegue la lista", func() bool { return r.catalog(t).Received })

	if code := run(); code != 0 {
		t.Fatalf("%d %q", code, errOut.String())
	}
	text := out.String()
	for _, want := range []string{
		"bw_pass (secreto, en este PC y en el celular, automática hasta " + time.UnixMilli(soon).Local().Format("2006-01-02 15:04") + ")\n",
		"github-user (texto, en el celular)\n",
		"prospecta-dev (secreto, en este PC)\n",
		"siempre (secreto, en el celular, automática, sin vencimiento)\n",
		"vencida (secreto, en el celular)\n", // its rule already expired
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("falta %q en:\n%s", want, text)
		}
	}
	if strings.Contains(text, "vencida (secreto, en el celular, automática") || strings.Count(text, "\n") != 5 {
		t.Fatalf("una regla vencida no es automática:\n%s", text)
	}
	if strings.Contains(text+errOut.String(), "valor-secreto-del-pc") || strings.Contains(text, "otro-valor-secreto") {
		t.Fatal("apareció un valor")
	}

	if code := run("--json"); code != 0 {
		t.Fatalf("%d %q", code, errOut.String())
	}
	var list []map[string]any
	must(t, json.Unmarshal(out.Bytes(), &list))
	wantJSON := []map[string]any{
		{"name": "bw_pass", "type": "secret", "pc": true, "phone": true, "auto": float64(soon)},
		{"name": "github-user", "type": "text", "pc": false, "phone": true, "auto": float64(0)},
		{"name": "prospecta-dev", "type": "secret", "pc": true, "phone": false, "auto": float64(0)},
		{"name": "siempre", "type": "secret", "pc": false, "phone": true, "auto": float64(-1)},
		{"name": "vencida", "type": "secret", "pc": false, "phone": true, "auto": float64(0)},
	}
	if !reflect.DeepEqual(list, wantJSON) {
		t.Fatalf("%v", list)
	}
	if strings.Contains(out.String(), "valor-secreto-del-pc") {
		t.Fatal("apareció un valor")
	}

	if code := run("--otra"); code != exitUsage {
		t.Fatal("una opción desconocida debe ser error de uso:", code)
	}
	if code := run("--help"); code != 0 || !strings.Contains(out.String(), "csign credenciales") {
		t.Fatal(code)
	}

	// Without the agent there is nothing to ask.
	must(t, r.client.Lock(ctx))
	if code := run(); code != 1 || !strings.Contains(errOut.String(), "cerrada") {
		t.Fatalf("%d %q", code, errOut.String())
	}
}
