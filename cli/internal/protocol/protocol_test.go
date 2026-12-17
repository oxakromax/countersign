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
	"flag"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

var update = flag.Bool("update", false, "regenera protocolo/vectores.json")

const vectorsPath = "../../../protocolo/vectores.json"

func seq(start byte, n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = start + byte(i)
	}
	return b
}

var (
	one  = Input{Name: "TOKEN", Type: TypeSecret, Saved: "npm"}
	user = Input{Name: "USUARIO", Label: "Usuario", Type: TypeText}
)

type fixture struct {
	k       Keys
	pc      ed25519.PrivateKey
	phone   SimulatedPhone
	spki    []byte
	mailbox string
	now     time.Time
}

func setup(t *testing.T) fixture {
	t.Helper()
	mb := NewID()
	k, err := DeriveKeys(randomBytes(32), mb)
	if err != nil {
		t.Fatal(err)
	}
	_, pc, _ := ed25519.GenerateKey(rand.Reader)
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	spki, _ := x509.MarshalPKIXPublicKey(&ec.PublicKey)
	return fixture{k, pc, SimulatedPhone{ec, k, mb}, spki, mb, time.Unix(1800000000, 0)}
}

func (f fixture) request(t *testing.T, inputs ...Input) (Envelope, *Pending, Request, []byte) {
	t.Helper()
	e, p, err := SealRequest(f.k, f.pc, f.mailbox, Request{Inputs: inputs, Reason: "prueba", Command: []string{"true"},
		CreatedAt: f.now.Unix(), ExpiresAt: f.now.Unix() + 300})
	if err != nil {
		t.Fatal(err)
	}
	r, h, err := OpenRequest(f.k, f.pc.Public().(ed25519.PublicKey), f.mailbox, e, f.now)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(h, p.Hash) {
		t.Fatal("hash distinto")
	}
	return e, p, r, h
}

func TestRoundTrip(t *testing.T) {
	f := setup(t)
	for _, n := range []int{0, 1, 247, 248, 249, 256, MaxValues - 10} {
		_, p, r, h := f.request(t, one, user)
		want := []string{strings.Repeat("x", n), "ñ<&>"[:2]}
		res, err := f.phone.Approve(r, h, want, f.now)
		if err != nil {
			t.Fatal(err)
		}
		d, got, err := p.OpenResponse(f.k, f.spki, res, f.now)
		if err != nil || d != Approve || !slices.Equal(got, want) {
			t.Fatalf("n=%d: %s %v", n, d, err)
		}
	}
	_, _, r, h := f.request(t, one)
	if _, err := f.phone.Approve(r, h, []string{strings.Repeat("x", MaxValues)}, f.now); err == nil {
		t.Fatal("aceptó un secreto demasiado largo")
	}
}

func TestApprovalAndDeny(t *testing.T) {
	f := setup(t)
	for _, in := range [][]Input{{one}, {one, user}, {}} {
		_, p, r, h := f.request(t, in...)
		res, _ := f.phone.Deny(r, h, f.now)
		if d, s, err := p.OpenResponse(f.k, f.spki, res, f.now); err != nil || d != Deny || s != nil {
			t.Fatal(in, d, err)
		}
	}
	_, p, r, h := f.request(t)
	res, _ := f.phone.Approve(r, h, nil, f.now)
	if d, _, err := p.OpenResponse(f.k, f.spki, res, f.now); err != nil || d != Approve {
		t.Fatal(d, err)
	}
}

func TestResponseRejections(t *testing.T) {
	f := setup(t)
	_, p, r, h := f.request(t, one)
	good, _ := f.phone.Approve(r, h, []string{"falso"}, f.now)
	_, p2, _, _ := f.request(t, one)
	other := setup(t)

	check := func(name string, p *Pending, spki []byte, res Response, at time.Time) {
		t.Helper()
		if _, s, err := p.OpenResponse(f.k, spki, res, at); err != ErrInvalid || s != nil {
			t.Errorf("%s: aceptado", name)
		}
	}
	check("repetida en otra solicitud", p2, f.spki, good, f.now)
	check("otro celular", p, other.spki, good, f.now)
	check("vencida", p, f.spki, good, f.now.Add(300*time.Second))
	check("sin algoritmo", p, f.spki, Response{good.Body, "", good.Sig}, f.now)

	body, _ := UnB64(good.Body)
	forged := Response{good.Body, AlgHS256, B64(sum(f.k.Mac, ResponseMsg(f.mailbox, r.ID, h, body)))}
	check("aprobación con HMAC", p, f.spki, forged, f.now)

	for i := range body {
		b := bytes.Clone(body)
		b[i] ^= 1
		check("cuerpo alterado", p, f.spki, Response{B64(b), good.Alg, good.Sig}, f.now)
	}
	// An approval request must not accept an attached secret.
	_, pa, ra, ha := f.request(t)
	var rb ResponseBody
	json.Unmarshal(body, &rb)
	rb.ID, rb.RequestHash = ra.ID, B64(ha)
	nb, _ := json.Marshal(rb)
	d := sha256.Sum256(ResponseMsg(f.mailbox, ra.ID, ha, nb))
	sig, _ := ecdsa.SignASN1(rand.Reader, f.phone.Key, d[:])
	check("aprobación con contenido", pa, f.spki, Response{B64(nb), AlgES256, B64(sig)}, f.now)
}

func TestRequestRejections(t *testing.T) {
	f := setup(t)
	e, _, _, _ := f.request(t, one)
	pub := f.pc.Public().(ed25519.PublicKey)
	other := setup(t)
	try := func(name string, k Keys, pub ed25519.PublicKey, mb string, e Envelope, at time.Time) {
		t.Helper()
		if _, _, err := OpenRequest(k, pub, mb, e, at); err != ErrInvalid {
			t.Errorf("%s: aceptado", name)
		}
	}
	try("otro PC", f.k, other.pc.Public().(ed25519.PublicKey), f.mailbox, e, f.now)
	try("otras claves", other.k, pub, f.mailbox, e, f.now)
	try("otro buzón", f.k, pub, other.mailbox, e, f.now)
	try("vencida", f.k, pub, f.mailbox, e, f.now.Add(301*time.Second))
	try("del futuro", f.k, pub, f.mailbox, e, f.now.Add(-121*time.Second))
	x := e
	x.ExpiresAt += 600
	try("vencimiento extendido", f.k, pub, f.mailbox, x, f.now)
	x = e
	x.ID = NewID()
	try("id cambiado", f.k, pub, f.mailbox, x, f.now)
}

func TestPairing(t *testing.T) {
	f := setup(t)
	mac := PairMAC(f.k.Mac, f.mailbox, f.spki, "POCO")
	if err := VerifyPairing(f.k.Mac, f.mailbox, f.spki, "POCO", mac); err != nil {
		t.Fatal(err)
	}
	if VerifyPairing(f.k.Mac, f.mailbox, setup(t).spki, "POCO", mac) == nil || VerifyPairing(f.k.Mac, f.mailbox, f.spki, "otro", mac) == nil {
		t.Fatal("emparejamiento alterado aceptado")
	}
	bad := []byte("no es una clave")
	if VerifyPairing(f.k.Mac, f.mailbox, bad, "x", PairMAC(f.k.Mac, f.mailbox, bad, "x")) == nil {
		t.Fatal("clave inválida aceptada")
	}
}

func TestUnpad(t *testing.T) {
	b, _ := pad([]byte("hola"))
	b[len(b)-1] = 1
	if _, err := unpad(b); err == nil {
		t.Fatal("relleno alterado aceptado")
	}
	b, _ = pad(nil)
	b[0] = 0xff
	if _, err := unpad(b); err == nil {
		t.Fatal("largo falso aceptado")
	}
}

type vectors struct {
	Nota       string   `json:"nota"`
	Now        int64    `json:"now"`
	Mailbox    string   `json:"mailbox"`
	PairSecret string   `json:"pairSecret"`
	KMeta      string   `json:"kMeta"`
	KMac       string   `json:"kMac"`
	PhoneToken string   `json:"phoneToken"`
	TokenHash  string   `json:"phoneTokenHash"`
	PcSeed     string   `json:"pcSigSeed"`
	PcPub      string   `json:"pcSigPub"`
	PhoneD     string   `json:"phoneSigD"`
	SPKI       string   `json:"spki"`
	Name       string   `json:"name"`
	PairMAC    string   `json:"pairMac"`
	SAS        string   `json:"sas"`
	PcEphPriv  string   `json:"pcEphPriv"`
	PhEphPriv  string   `json:"phoneEphPriv"`
	Values     []string `json:"values"`
	Request    Request  `json:"request"`
	Envelope   Envelope `json:"envelope"`
	ReqHash    string   `json:"requestHash"`
	Approve    Response `json:"approve"`
	Deny       Response `json:"deny"`
}

func TestVectors(t *testing.T) {
	if *update {
		v := vectors{Nota: "Claves de prueba, públicas a propósito. No usarlas nunca.", Now: 1800000000,
			Mailbox: B64(seq(0x10, 16)), PairSecret: B64(seq(0x20, 32)), PcSeed: B64(seq(0x40, 32)), PhoneD: B64(seq(0x60, 32)),
			PcEphPriv: B64(seq(0x80, 32)), PhEphPriv: B64(seq(0xa0, 32)), Name: "POCO de prueba ñ", Values: []string{"valor-falso-ñ-123", "usuario <de> prueba & ñ"}}
		ps, _ := UnB64(v.PairSecret)
		k, _ := DeriveKeys(ps, v.Mailbox)
		pc := ed25519.NewKeyFromSeed(seq(0x40, 32))
		ec, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), seq(0x60, 32))
		if err != nil {
			t.Fatal(err)
		}
		spki, _ := x509.MarshalPKIXPublicKey(&ec.PublicKey)
		v.KMeta, v.KMac, v.PhoneToken, v.TokenHash = B64(k.Meta), B64(k.Mac), k.PhoneToken, TokenHash(k.PhoneToken)
		v.PcPub, v.SPKI = B64(pc.Public().(ed25519.PublicKey)), B64(spki)
		v.PairMAC, v.SAS = B64(PairMAC(k.Mac, v.Mailbox, spki, v.Name)), SAS(v.Mailbox, pc.Public().(ed25519.PublicKey), spki)
		e1, _ := ecdh.X25519().NewPrivateKey(seq(0x80, 32))
		e2, _ := ecdh.X25519().NewPrivateKey(seq(0xa0, 32))
		env, _, err := sealRequest(k, pc, v.Mailbox, Request{ID: B64(seq(0x30, 16)), Inputs: []Input{{"NPM_TOKEN", "Token de npm", TypeSecret, "npm-publicar"}, {"NPM_USER", "", TypeText, ""}}, Reason: "publicar <paquete> & probar ñ",
			Command: []string{"npm", "publish"}, Cwd: "/tmp/demo", Host: "pc", Requester: "claude", CreatedAt: v.Now, ExpiresAt: v.Now + 300}, e1, seq(0xc0, 12))
		if err != nil {
			t.Fatal(err)
		}
		r, h, err := OpenRequest(k, pc.Public().(ed25519.PublicKey), v.Mailbox, env, time.Unix(v.Now, 0))
		if err != nil {
			t.Fatal(err)
		}
		ph := SimulatedPhone{ec, k, v.Mailbox}
		v.Envelope, v.Request, v.ReqHash = env, r, B64(h)
		v.Approve, _ = ph.approve(r, h, v.Values, v.Now+5, e2, seq(0xd0, 12))
		v.Deny, _ = ph.Deny(r, h, time.Unix(v.Now+5, 0))
		out, _ := json.MarshalIndent(v, "", "  ")
		if err := os.WriteFile(vectorsPath, append(out, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	raw, err := os.ReadFile(vectorsPath)
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	un := func(s string) []byte {
		b, err := UnB64(s)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	k, _ := DeriveKeys(un(v.PairSecret), v.Mailbox)
	if B64(k.Meta) != v.KMeta || B64(k.Mac) != v.KMac || k.PhoneToken != v.PhoneToken || TokenHash(k.PhoneToken) != v.TokenHash {
		t.Fatal("claves derivadas distintas")
	}
	if VerifyPairing(k.Mac, v.Mailbox, un(v.SPKI), v.Name, un(v.PairMAC)) != nil || SAS(v.Mailbox, un(v.PcPub), un(v.SPKI)) != v.SAS {
		t.Fatal("emparejamiento distinto")
	}
	_, h, err := OpenRequest(k, un(v.PcPub), v.Mailbox, v.Envelope, time.Unix(v.Now, 0))
	if err != nil || B64(h) != v.ReqHash {
		t.Fatal("solicitud distinta", err)
	}
	eph, _ := ecdh.X25519().NewPrivateKey(un(v.PcEphPriv))
	p := &Pending{v.Mailbox, v.Envelope.ID, v.Request.Inputs, v.Envelope.ExpiresAt, h, eph}
	d, s, err := p.OpenResponse(k, un(v.SPKI), v.Approve, time.Unix(v.Now+6, 0))
	if err != nil || d != Approve || !slices.Equal(s, v.Values) {
		t.Fatal("aprobación distinta", err)
	}
	if d, _, err := p.OpenResponse(k, un(v.SPKI), v.Deny, time.Unix(v.Now+6, 0)); err != nil || d != Deny {
		t.Fatal("rechazo distinto", err)
	}
	if strings.Contains(string(raw), "\\u003c") {
		t.Log("el motivo usa escapes JSON: se verifica sobre bytes exactos")
	}
}

func TestValuesMustMatchInputs(t *testing.T) {
	f := setup(t)
	for _, values := range [][]string{nil, {}, {"a"}, {"a", "b", "c"}} {
		_, p, r, h := f.request(t, one, user)
		res, err := f.phone.Approve(r, h, values, f.now)
		if err != nil {
			t.Fatal(err)
		}
		if _, got, err := p.OpenResponse(f.k, f.spki, res, f.now); err != ErrInvalid || got != nil {
			t.Errorf("aceptó %d valores para 2 campos", len(values))
		}
	}
}

func TestInvalidInputs(t *testing.T) {
	f := setup(t)
	nine := make([]Input, 9)
	for i := range nine {
		nine[i] = Input{Name: "A" + string(rune('0'+i)), Type: TypeText}
	}
	for name, in := range map[string][]Input{
		"repetido": {one, one}, "nombre": {{Name: "A-B", Type: TypeText}}, "vacío": {{Type: TypeText}},
		"tipo": {{Name: "A", Type: "archivo"}}, "credencial": {{Name: "A", Type: TypeSecret, Saved: "../x"}},
		"salto": {{Name: "A\n", Type: TypeText}}, "etiqueta": {{Name: "A", Type: TypeText, Label: strings.Repeat("ñ", 81)}}, "demasiados": nine,
	} {
		if _, _, err := SealRequest(f.k, f.pc, f.mailbox, Request{Inputs: in, ExpiresAt: f.now.Unix() + 300}); err != ErrInvalid {
			t.Errorf("%s: aceptado", name)
		}
	}
}
