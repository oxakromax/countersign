//go:build linux

package agent

import (
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/fakeworker"
	"github.com/oxakromax/countersign/cli/internal/protocol"
)

const syncPIN = "123456"

// syncPhone plays a phone paired with this PC.
type syncPhone struct {
	t     *testing.T
	fake  *fakeworker.Fake
	sim   protocol.SimulatedPhone
	pcPub ed25519.PublicKey
	key   *ecdh.PrivateKey
	pcKey []byte
	ack   int64
	seq   int64
}

type syncRig struct {
	phone  *syncPhone
	client *Client
	srv    *Server
	path   string // of the sync route, to count the calls
}

func newX25519(t *testing.T) *ecdh.PrivateKey {
	t.Helper()
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

// pairSync stores a pairing with a new simulated phone, replacing the last one.
func pairSync(t *testing.T, fake *fakeworker.Fake) *syncPhone {
	t.Helper()
	mailbox, root, seed := protocol.NewID(), make([]byte, 32), make([]byte, 32)
	rand.Read(root)
	rand.Read(seed)
	keys, err := protocol.DeriveKeys(root, mailbox)
	if err != nil {
		t.Fatal(err)
	}
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	spki, _ := x509.MarshalPKIXPublicKey(&ec.PublicKey)
	pcToken := protocol.NewID()
	pcPub := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	if err := config.SaveSecrets(root, seed, pcToken); err != nil {
		t.Fatal(err)
	}
	if err := config.SaveConfig(config.Config{Version: 1, URL: fake.URL(), Mailbox: mailbox,
		PCPub: protocol.B64(pcPub), PhoneName: "celular", PhoneSPKI: protocol.B64(spki)}); err != nil {
		t.Fatal(err)
	}
	fake.SeedPaired(mailbox, pcToken, keys.PhoneToken, "", "")
	return &syncPhone{t: t, fake: fake, pcPub: pcPub, key: newX25519(t),
		sim: protocol.SimulatedPhone{Key: ec, Keys: keys, Mailbox: mailbox}}
}

func newSyncRig(t *testing.T) *syncRig {
	t.Helper()
	_, opts, _ := testEnv(t)
	fake := fakeworker.New()
	t.Cleanup(fake.Close)
	phone := pairSync(t, fake)
	opts.SyncDelay = 20 * time.Millisecond
	srv, err := NewServer(opts)
	if err != nil {
		t.Fatal(err)
	}
	srv.sync.waits = slices.Repeat([]time.Duration{20 * time.Millisecond}, 200)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- srv.Serve(ctx) }()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	var c *Client
	eventually(t, "el agente atienda", func() bool {
		c, err = Dial(context.Background())
		return err == nil
	})
	must(t, c.CreateVault(ctx, syncPIN))
	return &syncRig{phone: phone, client: c, srv: srv, path: "/v1/mailboxes/" + phone.sim.Mailbox + "/sync"}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !ok(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("no pasó que %s", what)
		}
	}
}

// receive returns the next batch from the PC, opened with the phone's key.
func (p *syncPhone) receive() (*protocol.SyncBatch, []protocol.SyncOp) {
	p.t.Helper()
	var msgs []protocol.SyncMessage
	eventually(p.t, "llegue un cambio del PC", func() bool {
		var status int
		var err error
		msgs, status, err = p.fake.PhoneSync(p.sim.Keys.PhoneToken, p.sim.Mailbox, p.ack, nil)
		if err != nil || status != 200 {
			p.t.Fatal(status, err)
		}
		return len(msgs) > 0
	})
	b, err := protocol.OpenSyncFromPC(p.sim.Keys, p.pcPub, p.sim.Mailbox, msgs[0])
	if err != nil {
		p.t.Fatal(err)
	}
	p.ack, p.pcKey = b.Seq, b.Key
	ops, err := b.OpenValues(p.key)
	if err != nil {
		p.t.Fatal(err)
	}
	return b, ops
}

func (p *syncPhone) send(sign bool, ops ...protocol.SyncOp) {
	p.t.Helper()
	p.seq++
	m, err := p.sim.SealSync(p.seq, p.key.PublicKey().Bytes(), p.pcKey, ops, sign)
	if err != nil {
		p.t.Fatal(err)
	}
	if _, status, err := p.fake.PhoneSync(p.sim.Keys.PhoneToken, p.sim.Mailbox, p.ack, &m); err != nil || status != 200 {
		p.t.Fatal(status, err)
	}
}

func (r *syncRig) entries(t *testing.T) map[string]vaultEntryJSON {
	t.Helper()
	list, err := r.srv.vault.entries()
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]vaultEntryJSON{}
	for _, e := range list {
		out[e.Name] = e
	}
	return out
}

func (r *syncRig) activate(t *testing.T) {
	t.Helper()
	must(t, r.client.Unlock(context.Background(), syncPIN))
	if b, ops := r.phone.receive(); len(ops) != 0 || len(b.To) != 0 {
		t.Fatal("el saludo no debe llevar cambios")
	}
	r.phone.send(true)
}

func TestSyncSendsTheVaultOnceAccepted(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	must(t, r.client.Unlock(ctx, syncPIN))
	must(t, r.client.AddVaultEntry(ctx, "npm", typeSecret, "valor-1"))
	b, ops := r.phone.receive()
	if len(ops) != 0 {
		t.Fatal("mandó valores antes de conocer la clave del celular")
	}
	eventually(t, "el estado diga que falta aceptar", func() bool {
		st, err := r.client.Status(ctx)
		return err == nil && st.Sync != nil && st.Sync.State == "waiting" && st.Sync.Pending == 1
	})
	_ = b
	r.phone.send(true)
	if _, ops = r.phone.receive(); len(ops) != 1 || ops[0].Name != "npm" || ops[0].Value != "valor-1" {
		t.Fatal(ops)
	}
	must(t, r.client.AddVaultEntry(ctx, "usuario", typeText, "ana"))
	if _, ops = r.phone.receive(); len(ops) != 1 || ops[0].Name != "usuario" || ops[0].Type != typeText {
		t.Fatal("debía llegar solo lo nuevo", ops)
	}
	must(t, r.client.AddVaultEntry(ctx, "otro", typeSecret, "x"))
	r.phone.receive()
	must(t, r.client.RemoveVaultEntries(ctx, []string{"npm", "otro"}))
	_, ops = r.phone.receive()
	want := []protocol.SyncOp{{Op: protocol.SyncDelete, Name: "npm"}, {Op: protocol.SyncDelete, Name: "otro"}}
	if !reflect.DeepEqual(ops, want) {
		t.Fatal("el borrado por lotes debía llegar junto", ops)
	}
	eventually(t, "quede al día", func() bool {
		st, err := r.client.Status(ctx)
		return err == nil && *st.Sync == SyncStatus{State: "ok"}
	})
}

func TestSyncAppliesPhoneChanges(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	r.activate(t)
	r.phone.send(true, protocol.SyncOp{Op: protocol.SyncSet, Name: "del-celular", Type: typeSecret, Value: "v"})
	must(t, r.client.Sync(ctx))
	eventually(t, "llegue el valor del celular", func() bool { return r.entries(t)["del-celular"].Value == "v" })
	if r.entries(t)["del-celular"].Sync != syncSent {
		t.Fatal("no debe volver al celular lo que vino de ahí")
	}
	r.phone.send(false, protocol.SyncOp{Op: protocol.SyncDelete, Name: "del-celular"})
	must(t, r.client.Sync(ctx))
	eventually(t, "se borre en el PC", func() bool { return len(r.entries(t)) == 0 })
	if _, _, data := r.vault(t); len(data.Deleted) != 0 {
		t.Fatal("el borrado del celular no debe volver al celular")
	}
}

func (r *syncRig) vault(t *testing.T) (raw []byte, f vaultFile, data vaultData) {
	t.Helper()
	raw, err := os.ReadFile(r.srv.vaultPath)
	if err != nil {
		t.Fatal(err)
	}
	if data, err = r.srv.vault.read(); err != nil {
		t.Fatal(err)
	}
	return raw, f, data
}

func TestSyncIgnoresWhatItCannotTrust(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	must(t, r.client.Unlock(ctx, syncPIN))
	r.phone.receive()
	// Someone with the pairing secret but not the fingerprint.
	r.phone.send(false)
	must(t, r.client.Sync(ctx))
	calls := r.phone.fake.Count("POST", r.path)
	eventually(t, "el PC la revise", func() bool { return r.phone.fake.Count("POST", r.path) > calls+3 })
	if _, _, data := r.vault(t); len(data.Sync.Phone) != 0 {
		t.Fatal("aceptó una clave sin la huella")
	}
	r.phone.send(true)
	eventually(t, "se acepte la clave firmada", func() bool { _, _, d := r.vault(t); return len(d.Sync.Phone) == 32 })

	// A deletion signed by nobody and with another key.
	must(t, r.client.AddVaultEntry(ctx, "npm", typeSecret, "v"))
	r.phone.receive()
	real := r.phone.key
	r.phone.key = newX25519(t)
	r.phone.send(false, protocol.SyncOp{Op: protocol.SyncDelete, Name: "npm"})
	r.phone.key = real
	must(t, r.client.Sync(ctx))
	eventually(t, "se descarte el borrado ajeno", func() bool { _, _, d := r.vault(t); return d.Sync.Ack == r.phone.seq })
	if r.entries(t)["npm"].Value != "v" {
		t.Fatal("borró por orden de otra clave")
	}

	// Addressed to a vault that no longer exists.
	r.phone.pcKey = newX25519(t).PublicKey().Bytes()
	r.phone.send(false, protocol.SyncOp{Op: protocol.SyncDelete, Name: "npm"})
	must(t, r.client.Sync(ctx))
	eventually(t, "se descarte lo dirigido a otra bóveda", func() bool { _, _, d := r.vault(t); return d.Sync.Ack == r.phone.seq })
	if r.entries(t)["npm"].Value != "v" {
		t.Fatal("aplicó un cambio para otra bóveda")
	}
}

func TestSyncWithNewPhoneStartsOver(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	r.activate(t)
	must(t, r.client.AddVaultEntry(ctx, "npm", typeSecret, "v"))
	r.phone.receive()
	_, _, before := r.vault(t)
	r.phone = pairSync(t, r.phone.fake)
	must(t, r.client.Sync(ctx))
	if b, ops := r.phone.receive(); len(ops) != 0 || string(b.Key) == string(before.Sync.key().PublicKey().Bytes()) {
		t.Fatal("con otro celular debe empezar con otra clave y sin cambios")
	}
	r.phone.send(true)
	if _, ops := r.phone.receive(); len(ops) != 1 || ops[0].Value != "v" {
		t.Fatal(ops)
	}
}

func TestSyncUsesFewCalls(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	r.activate(t)
	eventually(t, "quede activa", func() bool { return r.srv.vault.syncSummary().active })
	time.Sleep(100 * time.Millisecond)
	calls := r.phone.fake.Count("POST", r.path)
	r.srv.sync.delay = 200 * time.Millisecond
	for _, name := range []string{"a", "b", "c", "d"} {
		must(t, r.client.AddVaultEntry(ctx, name, typeSecret, "v"))
	}
	eventually(t, "se envíen los cuatro", func() bool { return r.srv.vault.syncSummary().pending == 0 })
	time.Sleep(100 * time.Millisecond)
	if n := r.phone.fake.Count("POST", r.path) - calls; n != 1 {
		t.Fatalf("cuatro cambios seguidos usaron %d llamadas", n)
	}
	r.srv.sync.kick(syncIfStale)
	time.Sleep(100 * time.Millisecond)
	if n := r.phone.fake.Count("POST", r.path) - calls; n != 1 {
		t.Fatal("abrir la app repitió una sincronización reciente")
	}
}

func TestSyncStopsWithVaultLocked(t *testing.T) {
	r, ctx := newSyncRig(t), context.Background()
	r.activate(t)
	eventually(t, "quede activa", func() bool { return r.srv.vault.syncSummary().active })
	must(t, r.client.Lock(ctx))
	if err := r.client.Sync(ctx); err != ErrUnavailable {
		t.Fatal(err)
	}
	if st, err := r.client.Status(ctx); err != nil || st.Sync != nil {
		t.Fatal("con la bóveda cerrada no debe informar nada", err)
	}
}

// What was deleted or changed during the call must not be taken as sent.
func TestDeliveredComparesWithTheCurrentVault(t *testing.T) {
	d := vaultData{Sync: &vaultSync{Phone: make([]byte, 32)}}
	for _, n := range []string{"igual", "cambia", "borrada"} {
		d.set(vaultEntryJSON{Name: n, Type: typeSecret, Value: "v"})
	}
	ops, ok := d.outgoing()
	if !ok || len(ops) != 3 {
		t.Fatal(ops)
	}
	d.set(vaultEntryJSON{Name: "cambia", Type: typeSecret, Value: "otro"})
	d.remove("borrada")
	d.delivered(5, ops)
	if d.Entries[d.find("igual")].Sync != syncSent || d.Entries[d.find("cambia")].Sync != "" || !slices.Equal(d.Deleted, []string{"borrada"}) {
		t.Fatalf("%+v", d)
	}
	d.set(vaultEntryJSON{Name: "enorme", Type: typeSecret, Value: strings.Repeat("x", protocol.MaxValues)})
	if ops, _ = d.outgoing(); len(ops) != 2 || d.Entries[d.find("enorme")].Sync != syncSkip {
		t.Fatal("lo que no cabe debe marcarse y no bloquear lo demás", len(ops))
	}
}

func TestVaultReadsVersion1(t *testing.T) {
	path := filepath.Join(t.TempDir(), "boveda")
	salt, _ := randomBytes(saltLen)
	key := deriveKey(syncPIN, salt)
	gcm, err := vaultGCM(key)
	must(t, err)
	nonce, _ := randomBytes(nonceLen)
	plain, _ := json.Marshal([]map[string]string{{"name": "npm", "type": "secret", "value": "v"}})
	must(t, writeVaultFile(path, salt, nonce, gcm.Seal(nil, nonce, plain, nil)))
	raw, _ := os.ReadFile(path)
	must(t, os.WriteFile(path, []byte(strings.Replace(string(raw), `"version":2`, `"version":1`, 1)), 0o600))

	v := newVaultStore(path, time.Now)
	must(t, v.Unlock(syncPIN))
	if st := v.syncSummary(); st.active || st.pending != 1 {
		t.Fatalf("%+v", st)
	}
	must(t, v.Add("otro", typeSecret, "w"))
	if f, err := readVaultFile(path); err != nil || f.Version != 2 {
		t.Fatal(f.Version, err)
	}
	v.Lock()
	must(t, v.Unlock(syncPIN))
	if list, err := v.entries(); err != nil || len(list) != 2 || list[0].Value != "v" {
		t.Fatal(list, err)
	}
}

func TestVaultRemoveIsAllOrNothing(t *testing.T) {
	v := newVaultStore(filepath.Join(t.TempDir(), "boveda"), time.Now)
	must(t, v.Create(syncPIN))
	must(t, v.Unlock(syncPIN))
	must(t, v.Add("a", typeSecret, "1"))
	must(t, v.Add("b", typeSecret, "2"))
	if err := v.Remove("a", "falta"); err != ErrNotFound {
		t.Fatal(err)
	}
	if list, _ := v.List(); len(list) != 2 {
		t.Fatal("borró a medias", list)
	}
	must(t, v.Remove("a", "b"))
}
