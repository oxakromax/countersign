package protocol

import (
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func (f fixture) requestV(t *testing.T, v int, inputs ...Input) (*Pending, Request, []byte) {
	t.Helper()
	var eph *ecdh.PrivateKey
	if len(inputs) > 0 {
		var err error
		if eph, err = ecdh.X25519().GenerateKey(rand.Reader); err != nil {
			t.Fatal(err)
		}
	}
	e, p, err := sealRequestV(f.k, f.pc, f.mailbox, Request{ID: NewID(), Inputs: inputs, Reason: "prueba",
		Command: []string{"true"}, CreatedAt: f.now.Unix(), ExpiresAt: f.now.Unix() + 300}, v, eph, randomBytes(12))
	if err != nil {
		t.Fatal(err)
	}
	r, h, err := OpenRequest(f.k, f.pc.Public().(ed25519.PublicKey), f.mailbox, e, f.now)
	if err != nil {
		t.Fatal(err)
	}
	return p, r, h
}

func newAutoKey(t *testing.T) (*ecdsa.PrivateKey, []byte, string) {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	spki, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	return k, spki, B64(spki)
}

func TestV2RequestAndResponseFields(t *testing.T) {
	f := setup(t)
	_, _, r0, _ := f.request(t, one)
	if r0.V != VersionV2 {
		t.Fatalf("SealRequest no emitió v2: %d", r0.V)
	}

	_, p, r, h := f.request(t, one)
	_, autoSPKI, autoB64 := newAutoKey(t)
	res, err := f.phone.ApproveV2(r, h, []string{"secreto"}, f.now, MaxRemember, autoB64)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := UnB64(res.Body)
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		t.Fatal(err)
	}
	if _, ok := fields["remember"]; !ok {
		t.Fatal("v2 sin remember")
	}
	if _, ok := fields["autoKey"]; !ok {
		t.Fatal("v2 sin autoKey")
	}
	got, err := p.OpenResponseV2(f.k, f.spki, nil, res, f.now)
	if err != nil || got.Decision != Approve || got.Alg != AlgES256 || !slices.Equal(got.Values, []string{"secreto"}) ||
		got.Remember != MaxRemember || got.AutoKey != autoB64 || got.DecidedAt != f.now.Unix() {
		t.Fatalf("resultado v2 inesperado: %+v %v", got, err)
	}
	// La autoKey recibida se debe poder verificar como SPKI P-256 válido.
	if _, err := parseP256(autoSPKI); err != nil {
		t.Fatal(err)
	}

	// ES256 con autoKey vacía y remember 0 son válidos y permiten borrar la guardada.
	res, err = f.phone.ApproveV2(r, h, []string{"secreto"}, f.now, 0, "")
	if err != nil {
		t.Fatal(err)
	}
	got, err = p.OpenResponseV2(f.k, f.spki, autoSPKI, res, f.now)
	if err != nil || got.AutoKey != "" || got.Remember != 0 || got.Alg != AlgES256 {
		t.Fatalf("aprobación vacía inesperada: %+v %v", got, err)
	}

	// Approve sin campos con autoKey válida también se acepta (autoKey no exige saved).
	_, p0, r0, h0 := f.request(t)
	res, err = f.phone.ApproveV2(r0, h0, nil, f.now, 0, autoB64)
	if err != nil {
		t.Fatal(err)
	}
	got, err = p0.OpenResponseV2(f.k, f.spki, nil, res, f.now)
	if err != nil || got.Decision != Approve || got.AutoKey != autoB64 || got.Values != nil {
		t.Fatalf("aprobación sin campos inesperada: %+v %v", got, err)
	}

	// Deny v2 lleva los campos presentes con 0 y "".
	res, err = f.phone.Deny(r, h, f.now)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ = UnB64(res.Body)
	if !strings.Contains(string(raw), `"remember":0`) || !strings.Contains(string(raw), `"autoKey":""`) {
		t.Fatalf("deny v2 sin campos v2: %s", raw)
	}
	got, err = p.OpenResponseV2(f.k, f.spki, autoSPKI, res, f.now)
	if err != nil || got.Decision != Deny || got.Alg != AlgHS256 || got.Remember != 0 || got.AutoKey != "" || got.Values != nil {
		t.Fatalf("deny v2 inesperado: %+v %v", got, err)
	}

	// v1 no incluye los campos nuevos al serializar.
	old, err := json.Marshal(ResponseBody{V: Version, ID: r.ID, RequestHash: B64(h), Decision: Approve, DecidedAt: 1})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(old), "remember") || strings.Contains(string(old), "autoKey") {
		t.Fatalf("v1 incluyó campos v2: %s", old)
	}
}

func TestV2V1Negotiation(t *testing.T) {
	f := setup(t)
	// v1 sigue aceptando solicitudes v1 y respuestas v1.
	p1, r1, h1 := f.requestV(t, Version, one)
	if r1.V != Version {
		t.Fatal("solicitud v1 alterada")
	}
	res1, err := f.phone.Approve(r1, h1, []string{"a"}, f.now)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := p1.OpenResponse(f.k, f.spki, res1, f.now); err != nil {
		t.Fatal("respuesta v1 rechazada", err)
	}

	// v1 con respuesta v2 se rechaza.
	_, p2, r2, h2 := f.request(t, one)
	res2, _ := f.phone.ApproveV2(r2, h2, []string{"a"}, f.now, 0, "")
	if _, err := p1.OpenResponseV2(f.k, f.spki, nil, res2, f.now); err != ErrInvalid {
		t.Fatal("v1 aceptó respuesta v2")
	}
	// v2 con respuesta v1 se rechaza.
	if _, err := p2.OpenResponseV2(f.k, f.spki, nil, res1, f.now); err != ErrInvalid {
		t.Fatal("v2 aceptó respuesta v1")
	}

	// v1 con campos v2 presentes se rechaza, aunque los valores sean neutros.
	body := map[string]any{"v": 1, "id": r1.ID, "requestHash": B64(h1), "decision": Approve,
		"ephPub": "", "nonce": "", "ct": "", "decidedAt": f.now.Unix(), "remember": 0, "autoKey": ""}
	b, _ := json.Marshal(body)
	res := signedResponse(t, f.phone, r1, h1, b, AlgES256, f.phone.Key)
	if _, err := p1.OpenResponseV2(f.k, f.spki, nil, res, f.now); err != ErrInvalid {
		t.Fatal("v1 aceptó campos v2")
	}

	// v2 sin remember o sin autoKey se rechaza.
	for _, field := range []string{"remember", "autoKey"} {
		missing := mutateBody(t, res2, func(m map[string]any) { delete(m, field) })
		res := signedResponse(t, f.phone, r2, h2, missing, AlgES256, f.phone.Key)
		if _, err := p2.OpenResponseV2(f.k, f.spki, nil, res, f.now); err != ErrInvalid {
			t.Errorf("v2 sin %s aceptado", field)
		}
		// Mismo cuerpo sin el campo pero con la firma original también se rechaza.
		if _, err := p2.OpenResponseV2(f.k, f.spki, nil, Response{Body: B64(missing), Alg: AlgES256, Sig: res2.Sig}, f.now); err != ErrInvalid {
			t.Fatalf("cuerpo alterado aceptado (%s)", field)
		}
	}
}

func TestES256AValid(t *testing.T) {
	f := setup(t)
	auto, autoSPKI, _ := newAutoKey(t)
	savedTwo := Input{Name: "USUARIO", Type: TypeText, Saved: "usuario"}
	_, p, r, h := f.request(t, one, savedTwo)
	if r.V != VersionV2 {
		t.Fatal("no es v2")
	}
	res, err := f.phone.ApproveAuto(r, h, []string{"secreto", "texto"}, f.now, auto)
	if err != nil {
		t.Fatal(err)
	}
	got, err := p.OpenResponseV2(f.k, f.spki, autoSPKI, res, f.now)
	if err != nil || got.Decision != Approve || got.Alg != AlgES256A || got.Remember != 0 || got.AutoKey != "" ||
		!slices.Equal(got.Values, []string{"secreto", "texto"}) {
		t.Fatalf("ES256A válida rechazada: %+v %v", got, err)
	}
	// El wrapper v1 no tiene autoKey guardada: ES256A falla cerrado.
	if _, _, err := p.OpenResponse(f.k, f.spki, res, f.now); err != ErrInvalid {
		t.Fatal("OpenResponse aceptó ES256A sin autoKey")
	}
}

func TestES256ARejections(t *testing.T) {
	f := setup(t)
	auto, autoSPKI, autoB64 := newAutoKey(t)
	_, otherSPKI, _ := newAutoKey(t)
	_, p, r, h := f.request(t, one)
	good, err := f.phone.ApproveAuto(r, h, []string{"secreto"}, f.now, auto)
	if err != nil {
		t.Fatal(err)
	}
	reject := func(name string, p *Pending, saved []byte, res Response) {
		t.Helper()
		if _, err := p.OpenResponseV2(f.k, f.spki, saved, res, f.now); err != ErrInvalid {
			t.Errorf("%s: aceptado", name)
		}
	}
	reject("sin autoKey guardada", p, nil, good)
	reject("autoKey vacía", p, []byte{}, good)
	reject("otra autoKey", p, otherSPKI, good)
	reject("autoKey inválida", p, []byte("no-es-spki"), good)

	// Solicitud con un campo sin saved.
	_, pUnsaved, rUnsaved, hUnsaved := f.request(t, one, user)
	res, _ := f.phone.ApproveAuto(rUnsaved, hUnsaved, []string{"a", "b"}, f.now, auto)
	reject("input sin saved", pUnsaved, autoSPKI, res)

	// Solicitud sin campos.
	_, pNone, rNone, hNone := f.request(t)
	res, _ = f.phone.ApproveAuto(rNone, hNone, nil, f.now, auto)
	reject("sin inputs", pNone, autoSPKI, res)

	// remember != 0 y autoKey != "" con ES256A.
	for name, mutate := range map[string]func(*ResponseBody){
		"remember>0": func(b *ResponseBody) { b.Remember = 1 },
		"autoKey":    func(b *ResponseBody) { b.AutoKey = autoB64 },
	} {
		var b ResponseBody
		raw, _ := UnB64(good.Body)
		if err := json.Unmarshal(raw, &b); err != nil {
			t.Fatal(err)
		}
		mutate(&b)
		raw, _ = json.Marshal(b)
		res := signedResponse(t, f.phone, r, h, raw, AlgES256A, auto)
		reject("ES256A con "+name, p, autoSPKI, res)
	}

	// ES256A sobre v1.
	p1, r1, h1 := f.requestV(t, Version, one)
	res1, err := f.phone.ApproveAuto(r1, h1, []string{"secreto"}, f.now, auto)
	if err != nil {
		t.Fatal(err)
	}
	reject("ES256A sobre v1", p1, autoSPKI, res1)

	// ES256A no puede ser deny.
	denyBody, _ := json.Marshal(ResponseBody{V: VersionV2, ID: r.ID, RequestHash: B64(h), Decision: Deny, DecidedAt: f.now.Unix()})
	denyRes := signedResponse(t, f.phone, r, h, denyBody, AlgES256A, auto)
	reject("ES256A deny", p, autoSPKI, denyRes)
}

func TestV2ES256Rejections(t *testing.T) {
	f := setup(t)
	_, p, r, h := f.request(t, one)
	good, err := f.phone.ApproveV2(r, h, []string{"secreto"}, f.now, 60, "")
	if err != nil {
		t.Fatal(err)
	}
	var base ResponseBody
	raw, _ := UnB64(good.Body)
	if err := json.Unmarshal(raw, &base); err != nil {
		t.Fatal(err)
	}
	signed := func(b ResponseBody) Response {
		t.Helper()
		raw, err := json.Marshal(b)
		if err != nil {
			t.Fatal(err)
		}
		return signedResponse(t, f.phone, r, h, raw, AlgES256, f.phone.Key)
	}
	reject := func(name string, p *Pending, saved []byte, res Response) {
		t.Helper()
		if _, err := p.OpenResponseV2(f.k, f.spki, saved, res, f.now); err != ErrInvalid {
			t.Errorf("%s: aceptado", name)
		}
	}

	for _, rem := range []int64{-1, MaxRemember + 1, 999999} {
		b := base
		b.Remember = rem
		reject("remember fuera de rango", p, nil, signed(b))
	}
	// remember > 0 en solicitud sin ningún saved.
	_, pNoSaved, rNoSaved, hNoSaved := f.request(t, user)
	res, err := f.phone.ApproveV2(rNoSaved, hNoSaved, []string{"x"}, f.now, 60, "")
	if err != nil {
		t.Fatal(err)
	}
	reject("remember sin saved", pNoSaved, nil, res)

	// remember > 0 en deny.
	deny := ResponseBody{V: VersionV2, ID: r.ID, RequestHash: B64(h), Decision: Deny, DecidedAt: f.now.Unix(), Remember: 1}
	dBody, _ := json.Marshal(deny)
	dRes := Response{Body: B64(dBody), Alg: AlgHS256, Sig: B64(sum(f.k.Mac, ResponseMsg(f.mailbox, r.ID, h, dBody)))}
	reject("remember en deny", p, nil, dRes)

	// autoKey en deny.
	deny.AutoKey = B64(mustP256SPKI(t, elliptic.P256()))
	dBody, _ = json.Marshal(deny)
	dRes = Response{Body: B64(dBody), Alg: AlgHS256, Sig: B64(sum(f.k.Mac, ResponseMsg(f.mailbox, r.ID, h, dBody)))}
	reject("autoKey en deny", p, nil, dRes)

	// autoKey no es SPKI P-256 válido.
	valid := B64(mustP256SPKI(t, elliptic.P256()))
	p384 := B64(mustP256SPKI(t, elliptic.P384()))
	for name, key := range map[string]string{
		"base64 inválido": "***",
		"no SPKI":         B64([]byte("no-es-spki")),
		"curva P-384":     p384,
	} {
		b := base
		b.Remember, b.AutoKey = 0, key
		reject("autoKey "+name, p, nil, signed(b))
	}
	// autoKey vacía es válida.
	b := base
	b.Remember, b.AutoKey = 0, ""
	if got, err := p.OpenResponseV2(f.k, f.spki, nil, signed(b), f.now); err != nil || got.AutoKey != "" {
		t.Fatalf("autoKey vacía rechazada: %+v %v", got, err)
	}
	// autoKey P-256 válida en ES256 approve es válida.
	b.AutoKey = valid
	if got, err := p.OpenResponseV2(f.k, f.spki, nil, signed(b), f.now); err != nil || got.AutoKey != valid {
		t.Fatalf("autoKey válida rechazada: %+v %v", got, err)
	}
}

func mustP256SPKI(t *testing.T, curve elliptic.Curve) []byte {
	t.Helper()
	k, err := ecdsa.GenerateKey(curve, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	spki, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	return spki
}
