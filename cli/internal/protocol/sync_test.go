package protocol

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"math/big"
	"os"
	"reflect"
	"strings"
	"testing"
)

const syncVectorsPath = "../../../protocolo/sincronizacion.json"

func x25519Key(t *testing.T) *ecdh.PrivateKey {
	t.Helper()
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

var syncOps = []SyncOp{
	{Op: SyncSet, Name: "npm", Type: TypeSecret, Value: "uno"},
	{Op: SyncDelete, Name: "viejo"},
	{Op: SyncSet, Name: "usuario", Type: TypeText, Value: "ñandú \"<>&"},
}

func TestSyncRoundTrip(t *testing.T) {
	f := setup(t)
	pcKey, phKey := x25519Key(t), x25519Key(t)
	pcPub := f.pc.Public().(ed25519.PublicKey)
	m, err := SealSyncPC(f.k, f.pc, f.mailbox, 7, 3, pcKey.PublicKey().Bytes(), phKey.PublicKey().Bytes(), syncOps)
	if err != nil {
		t.Fatal(err)
	}
	b, err := OpenSyncFromPC(f.k, pcPub, f.mailbox, m)
	if err != nil {
		t.Fatal(err)
	}
	for _, o := range b.Ops {
		if o.Value != "" {
			t.Fatal("los valores no deben verse sin la clave privada")
		}
	}
	got, err := b.OpenValues(phKey)
	if err != nil || !reflect.DeepEqual(got, syncOps) {
		t.Fatalf("%v %v", got, err)
	}
	if _, err := b.OpenValues(pcKey); err == nil {
		t.Fatal("otra clave abrió los valores")
	}

	m, err = f.phone.SealSync(8, 3, phKey.PublicKey().Bytes(), pcKey.PublicKey().Bytes(), syncOps, true)
	if err != nil {
		t.Fatal(err)
	}
	b, err = OpenSyncFromPhone(f.k, f.spki, f.mailbox, m)
	if err != nil || !b.Signed {
		t.Fatal(err)
	}
	if got, err = b.OpenValues(pcKey); err != nil || !reflect.DeepEqual(got, syncOps) {
		t.Fatalf("%v %v", got, err)
	}

	greeting, err := SealSyncPC(f.k, f.pc, f.mailbox, 9, 3, pcKey.PublicKey().Bytes(), nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if b, err = OpenSyncFromPC(f.k, pcPub, f.mailbox, greeting); err != nil || len(b.Ops) != 0 || len(b.To) != 0 {
		t.Fatal(b, err)
	}
}

func TestSyncRejects(t *testing.T) {
	f, other := setup(t), setup(t)
	pcKey, phKey := x25519Key(t), x25519Key(t)
	key, to := phKey.PublicKey().Bytes(), pcKey.PublicKey().Bytes()
	pcPub := f.pc.Public().(ed25519.PublicKey)
	good, err := f.phone.SealSync(5, 3, key, to, syncOps, true)
	if err != nil {
		t.Fatal(err)
	}
	fromPC, err := SealSyncPC(f.k, f.pc, f.mailbox, 5, 3, key, to, syncOps)
	if err != nil {
		t.Fatal(err)
	}

	if _, err := OpenSyncFromPhone(f.k, other.spki, f.mailbox, good); err == nil {
		t.Error("aceptó la firma de otro celular")
	}
	if _, err := OpenSyncFromPhone(other.k, f.spki, f.mailbox, good); err == nil {
		t.Error("aceptó otra raíz")
	}
	if _, err := OpenSyncFromPhone(f.k, f.spki, other.mailbox, good); err == nil {
		t.Error("aceptó otro buzón")
	}
	if _, err := OpenSyncFromPhone(f.k, f.spki, f.mailbox, fromPC); err == nil {
		t.Error("aceptó un mensaje propio devuelto por el Worker")
	}
	if _, err := OpenSyncFromPC(f.k, pcPub, f.mailbox, good); err == nil {
		t.Error("el celular aceptó un mensaje propio")
	}
	if _, err := OpenSyncFromPC(f.k, other.pc.Public().(ed25519.PublicKey), f.mailbox, fromPC); err == nil {
		t.Error("aceptó la firma de otro PC")
	}
	moved := good
	moved.Seq = 6
	if _, err := OpenSyncFromPhone(f.k, f.spki, f.mailbox, moved); err == nil {
		t.Error("aceptó un número de orden cambiado")
	}

	unsigned, err := f.phone.SealSync(6, 3, key, to, syncOps, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := OpenSyncFromPhone(f.k, f.spki, f.mailbox, unsigned); err == nil {
		t.Error("aceptó valores sin huella")
	}
	onlyDelete, err := f.phone.SealSync(6, 3, key, to, syncOps[1:2], false)
	if err != nil {
		t.Fatal(err)
	}
	if b, err := OpenSyncFromPhone(f.k, f.spki, f.mailbox, onlyDelete); err != nil || b.Signed {
		t.Error("debía aceptar borrados sin huella y decir que no hay firma", err)
	}

	for name, ops := range map[string][]SyncOp{
		"repetido":     {syncOps[0], syncOps[0]},
		"nombre":       {{Op: SyncSet, Name: "Mal Nombre", Type: TypeSecret, Value: "x"}},
		"tipo":         {{Op: SyncSet, Name: "a", Type: "otro", Value: "x"}},
		"operación":    {{Op: "rename", Name: "a"}},
		"borrar valor": {{Op: SyncDelete, Name: "a", Type: TypeSecret}},
		"vacío":        {{Op: SyncSet, Name: "a", Type: TypeSecret}},
		"valor enorme": {{Op: SyncSet, Name: "a", Type: TypeSecret, Value: strings.Repeat("x", MaxValues)}},
		"no es texto":  {{Op: SyncSet, Name: "a", Type: TypeSecret, Value: "\xff"}},
	} {
		if _, err := SealSyncPC(f.k, f.pc, f.mailbox, 5, 3, key, to, ops); err == nil {
			t.Errorf("%s: se aceptó", name)
		}
	}
	if _, err := SealSyncPC(f.k, f.pc, f.mailbox, 5, 3, key, nil, syncOps); err == nil {
		t.Error("aceptó cambios sin destinatario")
	}
}

// The encrypted values must not be movable to other names, even for someone who
// can write a new body (the PC's own user, who has the keys).
func TestSyncValuesAreTiedToNames(t *testing.T) {
	f := setup(t)
	pcKey, phKey := x25519Key(t), x25519Key(t)
	m, err := SealSyncPC(f.k, f.pc, f.mailbox, 7, 3, pcKey.PublicKey().Bytes(), phKey.PublicKey().Bytes(), syncOps)
	if err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*SyncBatch){
		"nombre": func(b *SyncBatch) { b.Ops[0].Name = "otro" },
		"tipo":   func(b *SyncBatch) { b.Ops[0].Type = TypeText },
		"orden":  func(b *SyncBatch) { b.Seq++ },
		"emisor": func(b *SyncBatch) { b.Key = phKey.PublicKey().Bytes() },
		"menos":  func(b *SyncBatch) { b.Ops = b.Ops[:1] },
	} {
		b, err := OpenSyncFromPC(f.k, f.pc.Public().(ed25519.PublicKey), f.mailbox, m)
		if err != nil {
			t.Fatal(err)
		}
		change(b)
		if _, err := b.OpenValues(phKey); err == nil {
			t.Errorf("%s: se aceptó", name)
		}
	}
}

func TestSplitSyncOps(t *testing.T) {
	big := strings.Repeat("x", MaxValues-4)
	ops := []SyncOp{{Op: SyncSet, Name: "grande", Type: TypeSecret, Value: big}, {Op: SyncSet, Name: "excede", Type: TypeSecret, Value: big + "x"}}
	for i := range 70 {
		ops = append(ops, SyncOp{Op: SyncDelete, Name: "d" + string(rune('a'+i%26)) + strings.Repeat("z", i/26)})
	}
	batches, rejected := SplitSyncOps(ops)
	if len(rejected) != 1 || rejected[0] != "excede" {
		t.Fatal(rejected)
	}
	f := setup(t)
	key := x25519Key(t).PublicKey().Bytes()
	total := 0
	for i, b := range batches {
		if len(b) == 0 {
			t.Fatal("lote vacío")
		}
		total += len(b)
		m, err := SealSyncPC(f.k, f.pc, f.mailbox, int64(i+1), 3, key, key, b)
		if err != nil {
			t.Fatal(err)
		}
		if len(m.Box) > 48*1024 { // MAX_SYNC_BOX_BYTES in the Worker
			t.Fatalf("el mensaje mide %d", len(m.Box))
		}
	}
	if total != 71 {
		t.Fatal(total)
	}
}

type syncVector struct {
	Note      string      `json:"nota"`
	Mailbox   string      `json:"mailbox"`
	Root      string      `json:"root"`
	KSync     string      `json:"kSync"`
	PCSigPub  string      `json:"pcSigPub"`
	PhoneSPKI string      `json:"spki"`
	PCKeyPriv string      `json:"pcKeyPriv"`
	PCKey     string      `json:"pcKey"`
	PhKeyPriv string      `json:"phoneKeyPriv"`
	PhKey     string      `json:"phoneKey"`
	Ops       []SyncOp    `json:"ops"`
	Values    []string    `json:"values"`
	Greeting  SyncMessage `json:"pcGreeting"`
	FromPC    SyncMessage `json:"fromPc"`
	FromPhone SyncMessage `json:"fromPhone"`
	PhoneDel  SyncMessage `json:"fromPhoneDeleteUnsigned"`
	BadNoSig  SyncMessage `json:"rejectFromPhoneSetUnsigned"`
	// The phone's catalog (docs/PROTOCOLO.md, "cat"): a message without values
	// or fingerprint that carries it, and what it must decode to.
	PhoneCat SyncMessage    `json:"fromPhoneCatalog"`
	Catalog  []CatalogEntry `json:"catalog"`
}

var vectorCatalog = []CatalogEntry{
	{Name: "bw_pass", Type: TypeSecret, Auto: 1798466400000},
	{Name: "npm", Type: TypeSecret, Auto: CatalogAutoNone},
	{Name: "usuario", Type: TypeText, Auto: CatalogAutoForever},
}

func TestSyncVectors(t *testing.T) {
	root, mailbox := seq(0x40, 32), B64(seq(0x10, 16))
	k, err := DeriveKeys(root, mailbox)
	if err != nil {
		t.Fatal(err)
	}
	pc := ed25519.NewKeyFromSeed(seq(0x60, 32))
	d := new(big.Int).SetBytes(seq(1, 32))
	ec := &ecdsa.PrivateKey{D: d}
	ec.Curve = elliptic.P256()
	ec.X, ec.Y = ec.Curve.ScalarBaseMult(d.Bytes())
	spki, err := x509.MarshalPKIXPublicKey(&ec.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	x := func(start byte) *ecdh.PrivateKey {
		p, err := ecdh.X25519().NewPrivateKey(seq(start, 32))
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	pcKey, phKey := x(0x80), x(0xA0)
	pcPub, phPub := pcKey.PublicKey().Bytes(), phKey.PublicKey().Bytes()
	if *update {
		signPC := func(m []byte) ([]byte, error) { return ed25519.Sign(pc, m), nil }
		signPh := func(m []byte) ([]byte, error) {
			h := sha256.Sum256(m)
			return ecdsa.SignASN1(rand.Reader, ec, h[:])
		}
		must := func(m SyncMessage, err error) SyncMessage {
			if err != nil {
				t.Fatal(err)
			}
			return m
		}
		v := syncVector{
			Note:    "Generado por cli/internal/protocol (go test -run TestSyncVectors -update). Ver docs/PROTOCOLO.md, Sincronización.",
			Mailbox: mailbox, Root: B64(root), KSync: B64(k.Sync), PCSigPub: B64(pc.Public().(ed25519.PublicKey)), PhoneSPKI: B64(spki),
			PCKeyPriv: B64(pcKey.Bytes()), PCKey: B64(pcPub), PhKeyPriv: B64(phKey.Bytes()), PhKey: B64(phPub),
			Ops: syncOps, Values: []string{syncOps[0].Value, syncOps[2].Value},
			Greeting:  must(sealSync(k, SyncFromPC, mailbox, 1, 0, pcPub, nil, nil, x(0xB0), seq(1, 12), seq(2, 12), nil, signPC)),
			FromPC:    must(sealSync(k, SyncFromPC, mailbox, 2, 1, pcPub, phPub, syncOps, x(0xB1), seq(3, 12), seq(4, 12), nil, signPC)),
			FromPhone: must(sealSync(k, SyncFromPhone, mailbox, 3, 2, phPub, pcPub, syncOps, x(0xB2), seq(5, 12), seq(6, 12), nil, signPh)),
			PhoneDel:  must(sealSync(k, SyncFromPhone, mailbox, 4, 3, phPub, pcPub, syncOps[1:2], x(0xB3), seq(7, 12), seq(8, 12), nil, nil)),
			BadNoSig:  must(sealSync(k, SyncFromPhone, mailbox, 5, 4, phPub, pcPub, syncOps, x(0xB4), seq(9, 12), seq(10, 12), nil, nil)),
			PhoneCat:  must(sealSync(k, SyncFromPhone, mailbox, 6, 5, phPub, pcPub, nil, x(0xB5), seq(11, 12), seq(12, 12), vectorCatalog, nil)),
			Catalog:   vectorCatalog,
		}
		raw, _ := json.MarshalIndent(v, "", "  ")
		if err := os.WriteFile(syncVectorsPath, append(raw, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	raw, err := os.ReadFile(syncVectorsPath)
	if err != nil {
		t.Fatal(err)
	}
	var v syncVector
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if v.KSync != B64(k.Sync) || v.PCKey != B64(pcPub) || v.PhoneSPKI != B64(spki) {
		t.Fatal("las claves derivadas no coinciden con el archivo")
	}
	sig := pc.Public().(ed25519.PublicKey)
	if b, err := OpenSyncFromPC(k, sig, mailbox, v.Greeting); err != nil || len(b.Ops) != 0 {
		t.Fatal("saludo", err)
	}
	b, err := OpenSyncFromPC(k, sig, mailbox, v.FromPC)
	if err != nil {
		t.Fatal(err)
	}
	if ops, err := b.OpenValues(phKey); err != nil || b.Seen != 1 || !reflect.DeepEqual(ops, syncOps) {
		t.Fatal(b.Seen, ops, err)
	}
	b, err = OpenSyncFromPhone(k, spki, mailbox, v.FromPhone)
	if err != nil || b.Seen != 2 {
		t.Fatal(err)
	}
	if ops, err := b.OpenValues(pcKey); err != nil || !reflect.DeepEqual(ops, syncOps) {
		t.Fatal(ops, err)
	}
	if b, err := OpenSyncFromPhone(k, spki, mailbox, v.PhoneDel); err != nil || b.Signed {
		t.Fatal("borrado sin firma", err)
	}
	if _, err := OpenSyncFromPhone(k, spki, mailbox, v.BadNoSig); err == nil {
		t.Fatal("aceptó valores sin firma")
	}
	b, err = OpenSyncFromPhone(k, spki, mailbox, v.PhoneCat)
	if err != nil || b.Signed || !b.HasCatalog || len(b.Ops) != 0 || !reflect.DeepEqual(b.Catalog, v.Catalog) ||
		!reflect.DeepEqual(v.Catalog, vectorCatalog) {
		t.Fatal("catálogo del celular", err, b)
	}
	// The same bytes are not valid as a message from the PC.
	if _, err := OpenSyncFromPC(k, sig, mailbox, v.PhoneCat); err == nil {
		t.Fatal("aceptó un catálogo en la dirección del PC")
	}
}

// catalogBody builds a phone body that carries cat as raw JSON.
func catalogBody(t *testing.T, cat string) (SyncMessage, Keys, string) {
	t.Helper()
	root, mailbox := seq(0x40, 32), B64(seq(0x10, 16))
	k, err := DeriveKeys(root, mailbox)
	if err != nil {
		t.Fatal(err)
	}
	body := fmt.Sprintf(`{"v":1,"seq":7,"seen":0,"key":%q,"to":%q,"ops":[],"eph":"","nonce":"","ct":""%s}`,
		B64(seq(0xA0, 32)), B64(seq(0x80, 32)), cat)
	m, err := sealBody(k, SyncFromPhone, mailbox, 7, []byte(body), seq(1, 12), nil)
	if err != nil {
		t.Fatal(err)
	}
	return m, k, mailbox
}

func TestSyncCatalogValidation(t *testing.T) {
	entry := func(name, typ, auto string) string {
		return fmt.Sprintf(`{"name":%q,"type":%q,"auto":%s}`, name, typ, auto)
	}
	many := func(n int) string {
		var parts []string
		for i := range n {
			parts = append(parts, entry(fmt.Sprintf("n%04d", i), "secret", "0"))
		}
		return strings.Join(parts, ",")
	}
	valid := map[string]int{
		``:            -1, // no catalog at all: old phone app
		`,"cat":null`: -1,
		`,"cat":[]`:   0,
		`,"cat":[` + entry("a", "secret", "0") + `,` + entry("b", "text", "-1") + `,` + entry("c", "secret", "1798466400000") + `]`: 3,
		`,"cat":[` + entry("a.b_c-9", "text", "9007199254740992") + `]`:                                                             1,
		`,"cat":[` + many(MaxCatalog) + `]`: MaxCatalog,
		// Fields this version does not know are ignored, like in the body.
		`,"cat":[{"name":"a","type":"text","auto":0,"x":1}],"nuevo":true`: 1,
	}
	for cat, want := range valid {
		m, k, mailbox := catalogBody(t, cat)
		b, err := OpenSyncFromPhone(k, nil, mailbox, m)
		if err != nil || b.HasCatalog != (want >= 0) || len(b.Catalog) != max(want, 0) {
			t.Fatalf("%.80s: debía aceptarse con %d entradas: %v %v", cat, want, err, b)
		}
	}
	invalid := []string{
		`,"cat":[` + entry("b", "secret", "0") + `,` + entry("a", "secret", "0") + `]`, // unsorted
		`,"cat":[` + entry("a", "secret", "0") + `,` + entry("a", "text", "0") + `]`,   // repeated
		`,"cat":[` + entry("A", "secret", "0") + `]`,                                   // bad name
		`,"cat":[` + entry("con espacio", "secret", "0") + `]`,
		`,"cat":[` + entry("", "secret", "0") + `]`,
		`,"cat":[` + entry(strings.Repeat("a", 65), "secret", "0") + `]`,
		`,"cat":[` + entry("a", "otro", "0") + `]`,                  // bad type
		`,"cat":[` + entry("a", "", "0") + `]`,                      // no type
		`,"cat":[` + entry("a", "secret", "-2") + `]`,               // bad auto
		`,"cat":[` + entry("a", "secret", "9007199254740993") + `]`, // too big
		`,"cat":[` + entry("a", "secret", "1.5") + `]`,
		`,"cat":[` + entry("a", "secret", `"0"`) + `]`,
		`,"cat":[` + many(MaxCatalog+1) + `]`, // too many
		`,"cat":{}`,
		`,"cat":"x"`,
		`,"cat":[null]`,
	}
	for _, cat := range invalid {
		m, k, mailbox := catalogBody(t, cat)
		if _, err := OpenSyncFromPhone(k, nil, mailbox, m); err == nil {
			t.Fatalf("%.80s: debía rechazarse", cat)
		}
	}
	// Names that the sender would never produce are also refused when sealing.
	_, err := sealSync(Keys{}, SyncFromPhone, "m", 1, 0, seq(1, 32), seq(2, 32), nil, nil, nil, nil, []CatalogEntry{{Name: "B", Type: TypeText}}, nil)
	if err == nil {
		t.Fatal("selló un catálogo inválido")
	}
	// Only phone messages carry a catalog.
	_, err = sealSync(Keys{}, SyncFromPC, "m", 1, 0, seq(1, 32), seq(2, 32), nil, nil, nil, nil, []CatalogEntry{}, nil)
	if err == nil {
		t.Fatal("selló un catálogo en la dirección del PC")
	}
}

// An old PC reads the body into a struct that has no "cat": it must accept the
// message and read everything else the same. This is what keeps old csign
// builds working with a phone app that sends the catalog.
func TestSyncCatalogIsIgnoredByDecodersThatDoNotKnowIt(t *testing.T) {
	m, k, mailbox := catalogBody(t, `,"cat":[{"name":"npm","type":"secret","auto":-1}]`)
	plain, err := open(k.Sync, mustB64(t, m.Nonce), mustB64(t, m.Box), syncAAD(mailbox, SyncFromPhone, m.Seq))
	if err != nil {
		t.Fatal(err)
	}
	var sb signedBox
	if err := json.Unmarshal(plain, &sb); err != nil {
		t.Fatal(err)
	}
	// syncBody as it was before "cat".
	var old struct {
		V     int      `json:"v"`
		Seq   int64    `json:"seq"`
		Seen  *int64   `json:"seen"`
		Key   string   `json:"key"`
		To    string   `json:"to"`
		Ops   []SyncOp `json:"ops"`
		Eph   string   `json:"eph"`
		Nonce string   `json:"nonce"`
		CT    string   `json:"ct"`
	}
	if err := json.Unmarshal(mustB64(t, sb.P), &old); err != nil || old.V != 1 || old.Seq != 7 || old.Seen == nil || len(old.Ops) != 0 {
		t.Fatal("un decodificador sin «cat» no pudo leer el cuerpo", err)
	}
	// The signature covers the whole body, catalog included.
	if !bytes.Contains(mustB64(t, sb.P), []byte(`"cat"`)) {
		t.Fatal("el cuerpo debe llevar el catálogo")
	}
}

func mustB64(t *testing.T, s string) []byte {
	t.Helper()
	b, err := UnB64(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// Signed or not, the catalog is part of what the phone signs: changing it
// invalidates the signature.
func TestSyncCatalogIsSigned(t *testing.T) {
	root, mailbox := seq(0x40, 32), B64(seq(0x10, 16))
	k, _ := DeriveKeys(root, mailbox)
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	spki, _ := x509.MarshalPKIXPublicKey(&ec.PublicKey)
	sign := func(m []byte) ([]byte, error) {
		h := sha256.Sum256(m)
		return ecdsa.SignASN1(rand.Reader, ec, h[:])
	}
	build := func(auto string) SyncMessage {
		body := fmt.Sprintf(`{"v":1,"seq":7,"seen":0,"key":%q,"to":%q,"ops":[],"eph":"","nonce":"","ct":"","cat":[{"name":"a","type":"secret","auto":%s}]}`,
			B64(seq(0xA0, 32)), B64(seq(0x80, 32)), auto)
		good, err := sealBody(k, SyncFromPhone, mailbox, 7, []byte(body), seq(1, 12), sign)
		if err != nil {
			t.Fatal(err)
		}
		return good
	}
	if b, err := OpenSyncFromPhone(k, spki, mailbox, build("0")); err != nil || !b.Signed || b.Catalog[0].Auto != 0 {
		t.Fatal(err)
	}
	// A body whose catalog was altered after signing does not verify.
	body := `{"v":1,"seq":7,"seen":0,"key":%q,"to":%q,"ops":[],"eph":"","nonce":"","ct":"","cat":[{"name":"a","type":"secret","auto":%s}]}`
	orig := fmt.Sprintf(body, B64(seq(0xA0, 32)), B64(seq(0x80, 32)), "0")
	sig, _ := sign(SyncMsg(mailbox, SyncFromPhone, []byte(orig)))
	forged := fmt.Sprintf(body, B64(seq(0xA0, 32)), B64(seq(0x80, 32)), "-1")
	plain, _ := json.Marshal(signedBox{P: B64([]byte(forged)), S: B64(sig)})
	box, err := seal(k.Sync, seq(1, 12), plain, syncAAD(mailbox, SyncFromPhone, 7))
	if err != nil {
		t.Fatal(err)
	}
	m := SyncMessage{Seq: 7, Nonce: B64(seq(1, 12)), Box: B64(box)}
	if _, err := OpenSyncFromPhone(k, spki, mailbox, m); err == nil {
		t.Fatal("aceptó un catálogo cambiado después de firmar")
	}
}
