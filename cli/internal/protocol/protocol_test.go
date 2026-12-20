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
	check("sin algoritmo", p, f.spki, Response{Body: good.Body, Sig: good.Sig}, f.now)

	body, _ := UnB64(good.Body)
	forged := Response{Body: good.Body, Alg: AlgHS256, Sig: B64(sum(f.k.Mac, ResponseMsg(f.mailbox, r.ID, h, body)))}
	check("aprobación con HMAC", p, f.spki, forged, f.now)

	for i := range body {
		b := bytes.Clone(body)
		b[i] ^= 1
		check("cuerpo alterado", p, f.spki, Response{Body: B64(b), Alg: good.Alg, Sig: good.Sig}, f.now)
	}
	// An approval request must not accept an attached secret.
	_, pa, ra, ha := f.request(t)
	var rb ResponseBody
	json.Unmarshal(body, &rb)
	rb.ID, rb.RequestHash = ra.ID, B64(ha)
	nb, _ := json.Marshal(rb)
	d := sha256.Sum256(ResponseMsg(f.mailbox, ra.ID, ha, nb))
	sig, _ := ecdsa.SignASN1(rand.Reader, f.phone.Key, d[:])
	check("aprobación con contenido", pa, f.spki, Response{Body: B64(nb), Alg: AlgES256, Sig: B64(sig)}, f.now)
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
	pub := f.pc.Public().(ed25519.PublicKey)
	start := func() (*PCPairing, *SimulatedPairing) {
		t.Helper()
		pc, err := NewPCPairing(f.mailbox, pub, "pc-oxa")
		if err != nil {
			t.Fatal(err)
		}
		ph, err := NewSimulatedPairing(f.mailbox, pc.Secret(), pc.Commit(), f.phone.Key, "POCO ñ")
		if err != nil {
			t.Fatal(err)
		}
		return pc, ph
	}
	pc, ph := start()
	if _, err := pc.Reveal(); err != ErrInvalid {
		t.Fatal("reveló antes de fijar el celular")
	}
	a, err := pc.Accept(ph.Offer)
	if err != nil {
		t.Fatal(err)
	}
	rev, err := pc.Reveal()
	if err != nil {
		t.Fatal(err)
	}
	b, err := ph.Finish(rev)
	if err != nil || !bytes.Equal(a.Root, b.Root) || a.SAS != b.SAS || len(a.SAS) != 6 {
		t.Fatal("los dos lados no coinciden", err)
	}
	if bytes.Equal(a.Root, pc.Secret()) {
		t.Fatal("la raíz es el secreto del QR")
	}
	if _, err := pc.Accept(ph.Offer); err != ErrInvalid {
		t.Fatal("aceptó una segunda oferta")
	}

	other := setup(t)
	otherSPKI := B64(other.spki)
	for name, alter := range map[string]func(*PairOffer){
		"otra llave":      func(o *PairOffer) { o.SPKI = otherSPKI },
		"otro efímero":    func(o *PairOffer) { o.EphPub = B64(randomBytes(32)) },
		"otro nombre":     func(o *PairOffer) { o.Name = "otro" },
		"nombre hostil":   func(o *PairOffer) { o.Name = "x\x1b[8m" },
		"MAC alterado":    func(o *PairOffer) { o.MAC = B64(randomBytes(32)) },
		"base64 inválido": func(o *PairOffer) { o.SPKI = "***" },
	} {
		pc, ph := start()
		o := ph.Offer
		alter(&o)
		if _, err := pc.Accept(o); err != ErrInvalid {
			t.Errorf("%s: aceptado", name)
		}
	}
	for name, alter := range map[string]func(*PairReveal){
		"otra firma":   func(r *PairReveal) { r.SigPub = B64(other.pc.Public().(ed25519.PublicKey)) },
		"otro efímero": func(r *PairReveal) { r.EphPub = B64(randomBytes(32)) },
		"otro nonce":   func(r *PairReveal) { r.Nonce = B64(randomBytes(32)) },
		"otro nombre":  func(r *PairReveal) { r.Name = "otro" },
	} {
		r := rev
		alter(&r)
		if _, err := ph.Finish(r); err != ErrInvalid {
			t.Errorf("revelación con %s: aceptada", name)
		}
	}
	// Con un efímero de orden bajo el secreto compartido sería cero.
	pc, _ = start()
	low, err := NewSimulatedPairing(f.mailbox, pc.Secret(), pc.Commit(), f.phone.Key, "x")
	if err != nil {
		t.Fatal(err)
	}
	zero := make([]byte, 32)
	kPair, _, _ := DerivePairKeys(pc.Secret(), f.mailbox)
	low.Offer.EphPub = B64(zero)
	low.Offer.MAC = B64(sum(kPair, pairTranscript(f.mailbox, pc.Commit(), f.spki, zero, "x")))
	if _, err := pc.Accept(low.Offer); err != ErrInvalid {
		t.Error("aceptó un efímero de orden bajo")
	}
}

// Quien tiene una foto del QR y controla el Worker puede poner su propia llave, pero los códigos no calzan
// y no puede ajustarlos: fija su oferta antes de conocer el nonce y no puede cambiar lo que se revela.
func TestPairingPhotoAndHostileWorker(t *testing.T) {
	f, attacker := setup(t), setup(t)
	pc, _ := NewPCPairing(f.mailbox, f.pc.Public().(ed25519.PublicKey), "pc")
	real, _ := NewSimulatedPairing(f.mailbox, pc.Secret(), pc.Commit(), f.phone.Key, "POCO")
	evil, _ := NewSimulatedPairing(f.mailbox, pc.Secret(), pc.Commit(), attacker.phone.Key, "POCO")
	a, err := pc.Accept(evil.Offer)
	if err != nil {
		t.Fatal(err)
	}
	rev, _ := pc.Reveal()
	b, err := real.Finish(rev)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Equal(a.Root, b.Root) || a.SAS == b.SAS { // 1 en un millón por azar
		t.Fatal("el PC y el celular real quedaron de acuerdo pese al cambio")
	}
}

func TestDeviceName(t *testing.T) {
	for _, s := range []string{"", "a\nb", "\x1b[8m", "a\u202eb", "\xff", strings.Repeat("ñ", 65)} {
		if ValidDeviceName(s) {
			t.Errorf("aceptó %q", s)
		}
	}
	for _, s := range []string{"Mi celular 8", strings.Repeat("ñ", 64)} {
		if !ValidDeviceName(s) {
			t.Errorf("rechazó %q", s)
		}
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

type pairingVectors struct {
	Secret    string     `json:"secret"`
	Nonce     string     `json:"nonce"`
	PcPriv    string     `json:"pcEphPriv"`
	PhonePriv string     `json:"phoneEphPriv"`
	Commit    string     `json:"commit"`
	KPair     string     `json:"kPair"`
	PairToken string     `json:"pairToken"`
	TokenHash string     `json:"pairTokenHash"`
	Offer     PairOffer  `json:"offer"`
	Reveal    PairReveal `json:"reveal"`
	SAS       string     `json:"sas"`
}

type vectors struct {
	Nota       string         `json:"nota"`
	Now        int64          `json:"now"`
	Mailbox    string         `json:"mailbox"`
	Pairing    pairingVectors `json:"pairing"`
	Root       string         `json:"root"`
	KMeta      string         `json:"kMeta"`
	KMac       string         `json:"kMac"`
	PhoneToken string         `json:"phoneToken"`
	TokenHash  string         `json:"phoneTokenHash"`
	PcSeed     string         `json:"pcSigSeed"`
	PcPub      string         `json:"pcSigPub"`
	PhoneD     string         `json:"phoneSigD"`
	SPKI       string         `json:"spki"`
	PcEphPriv  string         `json:"pcEphPriv"`
	PhEphPriv  string         `json:"phoneEphPriv"`
	Values     []string       `json:"values"`
	Request    Request        `json:"request"`
	Envelope   Envelope       `json:"envelope"`
	ReqHash    string         `json:"requestHash"`
	Approve    Response       `json:"approve"`
	Deny       Response       `json:"deny"`
	V2         v2Vectors      `json:"v2"`
}

type v2Vectors struct {
	PhoneAutoD   string            `json:"phoneAutoD"`
	AutoKey      string            `json:"autoKey"`
	PcEphPriv    string            `json:"pcEphPriv"`
	PhoneEphPriv string            `json:"phoneEphPriv"`
	Remember     int64             `json:"remember"`
	Values       []string          `json:"values"`
	Request      Request           `json:"request"`
	Envelope     Envelope          `json:"envelope"`
	ReqHash      string            `json:"requestHash"`
	Approve      Response          `json:"approve"`
	ApproveAuto  Response          `json:"approveAuto"`
	Rejections   []vectorRejection `json:"rejections"`
}

type vectorRejection struct {
	Name         string   `json:"name"`
	Request      string   `json:"request"`
	SavedAutoKey string   `json:"savedAutoKey"`
	Response     Response `json:"response"`
}

func signedResponse(t *testing.T, sim SimulatedPhone, r Request, hash, body []byte, alg string, key *ecdsa.PrivateKey) Response {
	t.Helper()
	d := sha256.Sum256(ResponseMsg(sim.Mailbox, r.ID, hash, body))
	sig, err := ecdsa.SignASN1(rand.Reader, key, d[:])
	if err != nil {
		t.Fatal(err)
	}
	return Response{Body: B64(body), Alg: alg, Sig: B64(sig)}
}

func mutateBody(t *testing.T, res Response, mutate func(map[string]any)) []byte {
	t.Helper()
	raw, err := UnB64(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var m map[string]any
	if err := dec.Decode(&m); err != nil {
		t.Fatal(err)
	}
	mutate(m)
	out, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestVectors(t *testing.T) {
	if *update {
		v := vectors{Nota: "Claves de prueba, públicas a propósito. No usarlas nunca.", Now: 1800000000,
			Mailbox: B64(seq(0x10, 16)), PcSeed: B64(seq(0x40, 32)), PhoneD: B64(seq(0x60, 32)),
			PcEphPriv: B64(seq(0x80, 32)), PhEphPriv: B64(seq(0xa0, 32)), Values: []string{"valor-falso-ñ-123", "usuario <de> prueba & ñ"}}
		pc := ed25519.NewKeyFromSeed(seq(0x40, 32))
		ec, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), seq(0x60, 32))
		if err != nil {
			t.Fatal(err)
		}
		spki, _ := x509.MarshalPKIXPublicKey(&ec.PublicKey)
		pubSig := pc.Public().(ed25519.PublicKey)
		p1, _ := ecdh.X25519().NewPrivateKey(seq(0x01, 32))
		p2, _ := ecdh.X25519().NewPrivateKey(seq(0xe0, 32))
		pp, err := newPCPairing(v.Mailbox, seq(0x20, 32), pubSig, p1, seq(0x70, 32), "pc de prueba ñ")
		if err != nil {
			t.Fatal(err)
		}
		sp, err := newSimulatedPairing(v.Mailbox, pp.secret, pp.Commit(), spki, p2, "POCO de prueba ñ")
		if err != nil {
			t.Fatal(err)
		}
		done, err := pp.Accept(sp.Offer)
		if err != nil {
			t.Fatal(err)
		}
		rev, _ := pp.Reveal()
		kPair, tok, _ := DerivePairKeys(pp.secret, v.Mailbox)
		v.Pairing = pairingVectors{B64(pp.secret), B64(pp.nonce), B64(seq(0x01, 32)), B64(seq(0xe0, 32)), B64(pp.Commit()), B64(kPair), tok, TokenHash(tok), sp.Offer, rev, done.SAS}
		v.Root = B64(done.Root)
		k, _ := DeriveKeys(done.Root, v.Mailbox)
		v.KMeta, v.KMac, v.PhoneToken, v.TokenHash = B64(k.Meta), B64(k.Mac), k.PhoneToken, TokenHash(k.PhoneToken)
		v.PcPub, v.SPKI = B64(pc.Public().(ed25519.PublicKey)), B64(spki)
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

		// v2: solicitud, aprobación ES256 con autoKey y remember, y entrega automática ES256A.
		autoPriv, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), seq(0x68, 32))
		if err != nil {
			t.Fatal(err)
		}
		autoSPKI, _ := x509.MarshalPKIXPublicKey(&autoPriv.PublicKey)
		autoKey := B64(autoSPKI)
		v2 := v2Vectors{
			PhoneAutoD: B64(seq(0x68, 32)), AutoKey: autoKey,
			PcEphPriv: B64(seq(0x82, 32)), PhoneEphPriv: B64(seq(0xa4, 32)),
			Remember: 3600, Values: []string{"valor-falso-ñ-123", "usuario <de> prueba & ñ"},
		}
		e1v2, _ := ecdh.X25519().NewPrivateKey(seq(0x82, 32))
		envV2, _, err := sealRequestV(k, pc, v.Mailbox, Request{ID: B64(seq(0x31, 16)), Inputs: []Input{
			{Name: "NPM_TOKEN", Label: "Token de npm v2", Type: TypeSecret, Saved: "npm-publicar"},
			{Name: "NPM_USER", Label: "", Type: TypeText, Saved: "npm-usuario"},
		}, Reason: "publicar v2 <paquete> & ñ", Command: []string{"npm", "publish"}, Cwd: "/tmp/demo", Host: "pc", Requester: "claude",
			CreatedAt: v.Now, ExpiresAt: v.Now + 300}, VersionV2, e1v2, seq(0xc4, 12))
		if err != nil {
			t.Fatal(err)
		}
		rV2, hV2, err := OpenRequest(k, pc.Public().(ed25519.PublicKey), v.Mailbox, envV2, time.Unix(v.Now, 0))
		if err != nil {
			t.Fatal(err)
		}
		v2.Envelope, v2.Request, v2.ReqHash = envV2, rV2, B64(hV2)
		e2v2, _ := ecdh.X25519().NewPrivateKey(seq(0xa4, 32))
		v2.Approve, err = ph.approveFixed(rV2, hV2, v2.Values, v.Now+5, e2v2, seq(0xd4, 12), v2.Remember, autoKey, ec, AlgES256)
		if err != nil {
			t.Fatal(err)
		}
		e3v2, _ := ecdh.X25519().NewPrivateKey(seq(0xa8, 32))
		v2.ApproveAuto, err = ph.approveFixed(rV2, hV2, v2.Values, v.Now+5, e3v2, seq(0xd8, 12), 0, "", autoPriv, AlgES256A)
		if err != nil {
			t.Fatal(err)
		}

		rejections := []vectorRejection{
			{Name: "es256a_sin_autoKey_guardada", Request: "v2", SavedAutoKey: "", Response: v2.ApproveAuto},
		}
		// v2 aprobación ES256 con remember fuera de rango.
		var rb ResponseBody
		rawApprove, _ := UnB64(v2.Approve.Body)
		if err := json.Unmarshal(rawApprove, &rb); err != nil {
			t.Fatal(err)
		}
		badRemember := rb
		badRemember.Remember = MaxRemember + 1
		br, _ := json.Marshal(badRemember)
		rejections = append(rejections, vectorRejection{Name: "remember_fuera_de_rango", Request: "v2",
			Response: signedResponse(t, ph, rV2, hV2, br, AlgES256, ec)})
		// autoKey que no es un SPKI P-256 válido.
		badAuto := rb
		badAuto.Remember, badAuto.AutoKey = 0, B64([]byte("no-es-un-spki"))
		ba, _ := json.Marshal(badAuto)
		rejections = append(rejections, vectorRejection{Name: "autoKey_invalida", Request: "v2",
			Response: signedResponse(t, ph, rV2, hV2, ba, AlgES256, ec)})
		// v2 sin los campos nuevos (uno u otro).
		missing := mutateBody(t, v2.Approve, func(m map[string]any) { delete(m, "autoKey") })
		rejections = append(rejections, vectorRejection{Name: "v2_sin_autoKey", Request: "v2",
			Response: signedResponse(t, ph, rV2, hV2, missing, AlgES256, ec)})
		missingBoth := mutateBody(t, v2.Approve, func(m map[string]any) { delete(m, "remember"); delete(m, "autoKey") })
		rejections = append(rejections, vectorRejection{Name: "v2_sin_campos", Request: "v2",
			Response: signedResponse(t, ph, rV2, hV2, missingBoth, AlgES256, ec)})
		// v1 con campos v2 (deben rechazarse aunque estén presentes con valores válidos).
		withV1Fields := mutateBody(t, v.Approve, func(m map[string]any) { m["remember"] = 0; m["autoKey"] = autoKey })
		rejections = append(rejections, vectorRejection{Name: "v1_con_campos_v2", Request: "v1",
			Response: signedResponse(t, ph, r, h, withV1Fields, AlgES256, ec)})
		// ES256A sobre una solicitud v1 (la versión no coincide con el algoritmo nuevo).
		autoV1, err := ph.approveFixed(r, h, v.Values, v.Now+5, e2, seq(0xdc, 12), 0, "", autoPriv, AlgES256A)
		if err != nil {
			t.Fatal(err)
		}
		rejections = append(rejections, vectorRejection{Name: "es256a_sobre_v1", Request: "v1", SavedAutoKey: autoKey,
			Response: autoV1})
		v2.Rejections = rejections
		v.V2 = v2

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
	k, _ := DeriveKeys(un(v.Root), v.Mailbox)
	if B64(k.Meta) != v.KMeta || B64(k.Mac) != v.KMac || k.PhoneToken != v.PhoneToken || TokenHash(k.PhoneToken) != v.TokenHash {
		t.Fatal("claves derivadas distintas")
	}
	w := v.Pairing
	p1, _ := ecdh.X25519().NewPrivateKey(un(w.PcPriv))
	p2, _ := ecdh.X25519().NewPrivateKey(un(w.PhonePriv))
	pp, err := newPCPairing(v.Mailbox, un(w.Secret), un(v.PcPub), p1, un(w.Nonce), w.Reveal.Name)
	if err != nil || B64(pp.Commit()) != w.Commit {
		t.Fatal("compromiso distinto", err)
	}
	kPair, tok, _ := DerivePairKeys(un(w.Secret), v.Mailbox)
	if B64(kPair) != w.KPair || tok != w.PairToken || TokenHash(tok) != w.TokenHash {
		t.Fatal("claves de emparejamiento distintas")
	}
	sp, _ := newSimulatedPairing(v.Mailbox, un(w.Secret), un(w.Commit), un(v.SPKI), p2, w.Offer.Name)
	onPC, err1 := pp.Accept(w.Offer)
	onPhone, err2 := sp.Finish(w.Reveal)
	if err1 != nil || err2 != nil || sp.Offer != w.Offer || B64(onPC.Root) != v.Root || B64(onPhone.Root) != v.Root ||
		onPC.SAS != w.SAS || onPhone.SAS != w.SAS {
		t.Fatal("emparejamiento distinto", err1, err2)
	}
	_, h, err := OpenRequest(k, un(v.PcPub), v.Mailbox, v.Envelope, time.Unix(v.Now, 0))
	if err != nil || B64(h) != v.ReqHash {
		t.Fatal("solicitud distinta", err)
	}
	eph, _ := ecdh.X25519().NewPrivateKey(un(v.PcEphPriv))
	p := &Pending{Mailbox: v.Mailbox, ID: v.Envelope.ID, V: Version, Inputs: v.Request.Inputs, Expires: v.Envelope.ExpiresAt, Hash: h, eph: eph}
	d, s, err := p.OpenResponse(k, un(v.SPKI), v.Approve, time.Unix(v.Now+6, 0))
	if err != nil || d != Approve || !slices.Equal(s, v.Values) {
		t.Fatal("aprobación distinta", err)
	}
	if d, _, err := p.OpenResponse(k, un(v.SPKI), v.Deny, time.Unix(v.Now+6, 0)); err != nil || d != Deny {
		t.Fatal("rechazo distinto", err)
	}

	// Comprobación de los vectores v2.
	v2 := v.V2
	autoPriv, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), un(v2.PhoneAutoD))
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := x509.MarshalPKIXPublicKey(&autoPriv.PublicKey); B64(got) != v2.AutoKey {
		t.Fatal("autoKey distinta")
	}
	rV2, hV2, err := OpenRequest(k, un(v.PcPub), v.Mailbox, v2.Envelope, time.Unix(v.Now, 0))
	if err != nil || B64(hV2) != v2.ReqHash || rV2.V != VersionV2 || !slices.Equal(rV2.Inputs, v2.Request.Inputs) {
		t.Fatal("solicitud v2 distinta", err)
	}
	ephV2, _ := ecdh.X25519().NewPrivateKey(un(v2.PcEphPriv))
	pV2 := &Pending{Mailbox: v.Mailbox, ID: v2.Envelope.ID, V: VersionV2, Inputs: rV2.Inputs, Expires: v2.Envelope.ExpiresAt, Hash: hV2, eph: ephV2}
	res, err := pV2.OpenResponseV2(k, un(v.SPKI), nil, v2.Approve, time.Unix(v.Now+6, 0))
	if err != nil || res.Decision != Approve || res.Alg != AlgES256 || !slices.Equal(res.Values, v2.Values) ||
		res.Remember != v2.Remember || res.AutoKey != v2.AutoKey || res.DecidedAt != v.Now+5 {
		t.Fatalf("aprobación v2 distinta: %+v %v", res, err)
	}
	res, err = pV2.OpenResponseV2(k, un(v.SPKI), un(v2.AutoKey), v2.ApproveAuto, time.Unix(v.Now+6, 0))
	if err != nil || res.Decision != Approve || res.Alg != AlgES256A || !slices.Equal(res.Values, v2.Values) ||
		res.Remember != 0 || res.AutoKey != "" {
		t.Fatalf("aprobación automática distinta: %+v %v", res, err)
	}
	if _, err := pV2.OpenResponseV2(k, un(v.SPKI), nil, v2.ApproveAuto, time.Unix(v.Now+6, 0)); err != ErrInvalid {
		t.Fatal("ES256A sin autoKey guardada aceptada")
	}
	for _, rej := range v2.Rejections {
		target := pV2
		if rej.Request == "v1" {
			target = p
		}
		var savedAuto []byte
		if rej.SavedAutoKey != "" {
			savedAuto = un(rej.SavedAutoKey)
		}
		if _, err := target.OpenResponseV2(k, un(v.SPKI), savedAuto, rej.Response, time.Unix(v.Now+6, 0)); err != ErrInvalid {
			t.Errorf("rechazo v2 %q aceptado", rej.Name)
		}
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
