// Package protocol is the reference implementation of docs/PROTOCOLO.md.
package protocol

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"regexp"
	"strconv"
	"time"
	"unicode/utf8"
)

const (
	Version     = 1
	VersionV2   = 2
	TypeSecret  = "secret"
	TypeText    = "text"
	MaxInputs   = 8
	Approve     = "approve"
	Deny        = "deny"
	AlgES256    = "ES256"
	AlgES256A   = "ES256A"
	AlgHS256    = "HS256"
	MaxValues   = 16384
	MaxRemember = 28800
	padBlock    = 256
	prefix      = "vistobueno/v1/"
)

// ErrInvalid is returned for every verification failure, without saying which check failed.
var ErrInvalid = errors.New("mensaje inválido o alterado")

func B64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func UnB64(s string) ([]byte, error) { return base64.RawURLEncoding.Strict().DecodeString(s) }

// LP encodes fields unambiguously as uint32be length followed by the bytes.
func LP(fields ...[]byte) []byte {
	var out []byte
	for _, f := range fields {
		out = binary.BigEndian.AppendUint32(out, uint32(len(f)))
		out = append(out, f...)
	}
	return out
}

func NewID() string { return B64(randomBytes(16)) }

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b) // never returns an error since Go 1.24
	return b
}

func TokenHash(token string) string {
	h := sha256.Sum256([]byte(token))
	return B64(h[:])
}

// Keys are derived from the root secret agreed while pairing.
type Keys struct {
	Meta, Mac  []byte
	Sync       []byte
	PhoneToken string
}

func DeriveKeys(root []byte, mailbox string) (Keys, error) {
	if len(root) != 32 {
		return Keys{}, ErrInvalid
	}
	d := func(name string) ([]byte, error) {
		return hkdf.Key(sha256.New, root, []byte(mailbox), prefix+name, 32)
	}
	meta, err := d("meta")
	if err != nil {
		return Keys{}, err
	}
	mac, err := d("mac")
	if err != nil {
		return Keys{}, err
	}
	tok, err := d("phone-token")
	if err != nil {
		return Keys{}, err
	}
	sync, err := syncKeyFor(root, mailbox)
	if err != nil {
		return Keys{}, err
	}
	return Keys{Meta: meta, Mac: mac, Sync: sync, PhoneToken: B64(tok)}, nil
}

func sum(key, msg []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write(msg)
	return m.Sum(nil)
}

// Input is one value the person is asked for. Saved names a credential kept on the phone, if any.
type Input struct {
	Name  string `json:"name"`
	Label string `json:"label"`
	Type  string `json:"type"`
	Saved string `json:"saved"`
}

var (
	nameRE  = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,63}$`)
	savedRE = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)
)

// ValidInputs reports whether the inputs follow the protocol rules.
func ValidInputs(in []Input) bool {
	if in == nil || len(in) > MaxInputs {
		return false
	}
	seen := map[string]bool{}
	for _, i := range in {
		if !nameRE.MatchString(i.Name) || seen[i.Name] || (i.Type != TypeSecret && i.Type != TypeText) ||
			!utf8.ValidString(i.Label) || utf8.RuneCountInString(i.Label) > 80 ||
			(i.Saved != "" && !savedRE.MatchString(i.Saved)) {
			return false
		}
		seen[i.Name] = true
	}
	return true
}

type Request struct {
	V         int      `json:"v"`
	ID        string   `json:"id"`
	Reason    string   `json:"reason"`
	Command   []string `json:"command"`
	Inputs    []Input  `json:"inputs"`
	Cwd       string   `json:"cwd"`
	Host      string   `json:"host"`
	Requester string   `json:"requester"`
	CreatedAt int64    `json:"createdAt"`
	ExpiresAt int64    `json:"expiresAt"`
	EphPub    string   `json:"ephPub"`
}

// Envelope is what the Worker stores for a request.
type Envelope struct {
	ID        string `json:"id"`
	ExpiresAt int64  `json:"expiresAt"`
	Nonce     string `json:"nonce"`
	Box       string `json:"box"`
}

// Pending is the PC-side state needed to open the matching response.
type Pending struct {
	Mailbox string
	ID      string
	V       int
	Inputs  []Input
	Expires int64
	Hash    []byte
	eph     *ecdh.PrivateKey
}

type signedBox struct {
	P string `json:"p"`
	S string `json:"s"`
}

func requestMsg(mailbox, id string, p []byte) []byte {
	return LP([]byte(prefix+"request"), []byte(mailbox), []byte(id), p)
}

func requestAAD(mailbox, id string, expires int64) []byte {
	return LP([]byte(prefix+"request-box"), []byte(mailbox), []byte(id), []byte(strconv.FormatInt(expires, 10)))
}

func seal(key, nonce, plain, aad []byte) ([]byte, error) {
	g, err := gcm(key)
	if err != nil {
		return nil, err
	}
	return g.Seal(nil, nonce, plain, aad), nil
}

func open(key, nonce, ct, aad []byte) ([]byte, error) {
	g, err := gcm(key)
	if err != nil || len(nonce) != g.NonceSize() {
		return nil, ErrInvalid
	}
	out, err := g.Open(nil, nonce, ct, aad)
	if err != nil {
		return nil, ErrInvalid
	}
	return out, nil
}

func gcm(key []byte) (cipher.AEAD, error) {
	b, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(b)
}

// SealRequest fills V, ID and EphPub, then signs and encrypts the request.
// If r.V is zero it emits version 2, which is what the CLI always sends.
func SealRequest(k Keys, pc ed25519.PrivateKey, mailbox string, r Request) (Envelope, *Pending, error) {
	v := r.V
	if v == 0 {
		v = VersionV2
	}
	if v != Version && v != VersionV2 {
		return Envelope{}, nil, ErrInvalid
	}
	var eph *ecdh.PrivateKey
	if len(r.Inputs) > 0 {
		var err error
		if eph, err = ecdh.X25519().GenerateKey(rand.Reader); err != nil {
			return Envelope{}, nil, err
		}
	}
	r.ID = NewID()
	return sealRequestV(k, pc, mailbox, r, v, eph, randomBytes(12))
}

func sealRequest(k Keys, pc ed25519.PrivateKey, mailbox string, r Request, eph *ecdh.PrivateKey, nonce []byte) (Envelope, *Pending, error) {
	return sealRequestV(k, pc, mailbox, r, Version, eph, nonce)
}

func sealRequestV(k Keys, pc ed25519.PrivateKey, mailbox string, r Request, version int, eph *ecdh.PrivateKey, nonce []byte) (Envelope, *Pending, error) {
	if version != Version && version != VersionV2 {
		return Envelope{}, nil, ErrInvalid
	}
	r.V, r.EphPub = version, ""
	if r.Inputs == nil {
		r.Inputs = []Input{}
	}
	if r.Command == nil {
		r.Command = []string{}
	}
	if !ValidInputs(r.Inputs) || (len(r.Inputs) > 0) != (eph != nil) {
		return Envelope{}, nil, ErrInvalid
	}
	if eph != nil {
		r.EphPub = B64(eph.PublicKey().Bytes())
	}
	p, err := json.Marshal(r)
	if err != nil {
		return Envelope{}, nil, err
	}
	msg := requestMsg(mailbox, r.ID, p)
	plain, err := json.Marshal(signedBox{P: B64(p), S: B64(ed25519.Sign(pc, msg))})
	if err != nil {
		return Envelope{}, nil, err
	}
	box, err := seal(k.Meta, nonce, plain, requestAAD(mailbox, r.ID, r.ExpiresAt))
	if err != nil {
		return Envelope{}, nil, err
	}
	h := sha256.Sum256(msg)
	return Envelope{ID: r.ID, ExpiresAt: r.ExpiresAt, Nonce: B64(nonce), Box: B64(box)},
		&Pending{Mailbox: mailbox, ID: r.ID, V: version, Inputs: r.Inputs, Expires: r.ExpiresAt, Hash: h[:], eph: eph}, nil
}

// OpenRequest is the phone side; the PC uses it only in tests.
func OpenRequest(k Keys, pcPub ed25519.PublicKey, mailbox string, e Envelope, now time.Time) (Request, []byte, error) {
	var r Request
	nonce, err1 := UnB64(e.Nonce)
	box, err2 := UnB64(e.Box)
	if err1 != nil || err2 != nil {
		return r, nil, ErrInvalid
	}
	plain, err := open(k.Meta, nonce, box, requestAAD(mailbox, e.ID, e.ExpiresAt))
	if err != nil {
		return r, nil, ErrInvalid
	}
	var sb signedBox
	if json.Unmarshal(plain, &sb) != nil {
		return r, nil, ErrInvalid
	}
	p, err1 := UnB64(sb.P)
	s, err2 := UnB64(sb.S)
	msg := requestMsg(mailbox, e.ID, p)
	if err1 != nil || err2 != nil || len(pcPub) != ed25519.PublicKeySize || !ed25519.Verify(pcPub, msg, s) {
		return r, nil, ErrInvalid
	}
	if json.Unmarshal(p, &r) != nil || (r.V != Version && r.V != VersionV2) || r.ID != e.ID || r.ExpiresAt != e.ExpiresAt ||
		now.Unix() >= r.ExpiresAt || r.CreatedAt > now.Unix()+120 ||
		!ValidInputs(r.Inputs) || (len(r.Inputs) > 0) != (r.EphPub != "") {
		return Request{}, nil, ErrInvalid
	}
	h := sha256.Sum256(msg)
	return r, h[:], nil
}

type ResponseBody struct {
	V           int    `json:"v"`
	ID          string `json:"id"`
	RequestHash string `json:"requestHash"`
	Decision    string `json:"decision"`
	EphPub      string `json:"ephPub"`
	Nonce       string `json:"nonce"`
	CT          string `json:"ct"`
	DecidedAt   int64  `json:"decidedAt"`
	Remember    int64  `json:"remember"`
	AutoKey     string `json:"autoKey"`
}

// MarshalJSON keeps v1 bodies byte-compatible with the original format: the
// v2 fields only exist in version 2, where they are always present.
func (b ResponseBody) MarshalJSON() ([]byte, error) {
	if b.V == Version {
		return json.Marshal(struct {
			V           int    `json:"v"`
			ID          string `json:"id"`
			RequestHash string `json:"requestHash"`
			Decision    string `json:"decision"`
			EphPub      string `json:"ephPub"`
			Nonce       string `json:"nonce"`
			CT          string `json:"ct"`
			DecidedAt   int64  `json:"decidedAt"`
		}{b.V, b.ID, b.RequestHash, b.Decision, b.EphPub, b.Nonce, b.CT, b.DecidedAt})
	}
	return json.Marshal(struct {
		V           int    `json:"v"`
		ID          string `json:"id"`
		RequestHash string `json:"requestHash"`
		Decision    string `json:"decision"`
		EphPub      string `json:"ephPub"`
		Nonce       string `json:"nonce"`
		CT          string `json:"ct"`
		DecidedAt   int64  `json:"decidedAt"`
		Remember    int64  `json:"remember"`
		AutoKey     string `json:"autoKey"`
	}{b.V, b.ID, b.RequestHash, b.Decision, b.EphPub, b.Nonce, b.CT, b.DecidedAt, b.Remember, b.AutoKey})
}

// Response is what the phone uploads: base64url body plus its authentication.
type Response struct {
	Body string `json:"body"`
	Alg  string `json:"alg"`
	Sig  string `json:"sig"`
	// Sync is added by the Worker when the phone left vault changes for this
	// PC. Nothing signs it: it only says that it is worth asking for them.
	Sync bool `json:"sync,omitempty"`
}

func ResponseMsg(mailbox, id string, hash, body []byte) []byte {
	return LP([]byte(prefix+"response"), []byte(mailbox), []byte(id), hash, body)
}

func secretAAD(mailbox, id string) []byte {
	return LP([]byte(prefix+"secret-box"), []byte(mailbox), []byte(id))
}

func secretKey(priv *ecdh.PrivateKey, peer, hash, pcEph, phEph []byte) ([]byte, error) {
	pub, err := ecdh.X25519().NewPublicKey(peer)
	if err != nil {
		return nil, ErrInvalid
	}
	z, err := priv.ECDH(pub) // rejects the all-zero shared secret
	if err != nil {
		return nil, ErrInvalid
	}
	return hkdf.Key(sha256.New, z, hash, string(LP([]byte(prefix+"secret"), pcEph, phEph)), 32)
}

func pad(secret []byte) ([]byte, error) {
	if len(secret) > MaxValues {
		return nil, ErrInvalid
	}
	n := (4 + len(secret) + padBlock - 1) / padBlock * padBlock
	out := make([]byte, n)
	binary.BigEndian.PutUint32(out, uint32(len(secret)))
	copy(out[4:], secret)
	return out, nil
}

func unpad(b []byte) ([]byte, error) {
	if len(b) < padBlock || len(b)%padBlock != 0 {
		return nil, ErrInvalid
	}
	n := int(binary.BigEndian.Uint32(b))
	if n > MaxValues || n > len(b)-4 || len(bytes.Trim(b[4+n:], "\x00")) != 0 {
		return nil, ErrInvalid
	}
	return b[4 : 4+n], nil
}

// ResponseResult is the verified content of an accepted response. Alg tells
// whether it was signed automatically (ES256A), and the v2 fields must be
// persisted or applied by the caller.
type ResponseResult struct {
	Decision  string
	Values    []string
	Alg       string
	Remember  int64
	AutoKey   string
	DecidedAt int64
}

type responseBodyWire struct {
	V           int             `json:"v"`
	ID          string          `json:"id"`
	RequestHash string          `json:"requestHash"`
	Decision    string          `json:"decision"`
	EphPub      string          `json:"ephPub"`
	Nonce       string          `json:"nonce"`
	CT          string          `json:"ct"`
	DecidedAt   int64           `json:"decidedAt"`
	Remember    json.RawMessage `json:"remember"`
	AutoKey     json.RawMessage `json:"autoKey"`
}

func decodeResponseBody(body []byte, wantV int) (ResponseBody, error) {
	var w responseBodyWire
	if err := json.Unmarshal(body, &w); err != nil || w.V != wantV {
		return ResponseBody{}, ErrInvalid
	}
	b := ResponseBody{V: w.V, ID: w.ID, RequestHash: w.RequestHash, Decision: w.Decision,
		EphPub: w.EphPub, Nonce: w.Nonce, CT: w.CT, DecidedAt: w.DecidedAt}
	switch w.V {
	case Version:
		if len(w.Remember) != 0 || len(w.AutoKey) != 0 {
			return ResponseBody{}, ErrInvalid
		}
	case VersionV2:
		if len(w.Remember) == 0 || len(w.AutoKey) == 0 ||
			bytes.Equal(bytes.TrimSpace(w.Remember), []byte("null")) ||
			bytes.Equal(bytes.TrimSpace(w.AutoKey), []byte("null")) {
			return ResponseBody{}, ErrInvalid
		}
		if json.Unmarshal(w.Remember, &b.Remember) != nil || json.Unmarshal(w.AutoKey, &b.AutoKey) != nil {
			return ResponseBody{}, ErrInvalid
		}
		if b.Remember < 0 || b.Remember > MaxRemember {
			return ResponseBody{}, ErrInvalid
		}
	default:
		return ResponseBody{}, ErrInvalid
	}
	return b, nil
}

func hasSavedInput(inputs []Input) bool {
	for _, in := range inputs {
		if in.Saved != "" {
			return true
		}
	}
	return false
}

// OpenResponse authenticates the response before using any of its content.
// It returns the decision and, when approved, one value per requested input in the same order.
func (p *Pending) OpenResponse(k Keys, phoneSPKI []byte, res Response, now time.Time) (string, []string, error) {
	r, err := p.OpenResponseV2(k, phoneSPKI, nil, res, now)
	if err != nil {
		return "", nil, err
	}
	return r.Decision, r.Values, nil
}

// OpenResponseV2 is OpenResponse for v1 and v2 requests. autoKey is the P-256
// SPKI saved for this pairing (or nil); it is only used to verify ES256A.
func (p *Pending) OpenResponseV2(k Keys, phoneSPKI, autoKey []byte, res Response, now time.Time) (ResponseResult, error) {
	if now.Unix() >= p.Expires {
		return ResponseResult{}, ErrInvalid
	}
	body, err1 := UnB64(res.Body)
	sig, err2 := UnB64(res.Sig)
	if err1 != nil || err2 != nil {
		return ResponseResult{}, ErrInvalid
	}
	msg := ResponseMsg(p.Mailbox, p.ID, p.Hash, body)
	var allowed string
	switch res.Alg {
	case AlgES256:
		pub, err := parseP256(phoneSPKI)
		d := sha256.Sum256(msg)
		if err != nil || !ecdsa.VerifyASN1(pub, d[:], sig) {
			return ResponseResult{}, ErrInvalid
		}
		allowed = Approve
	case AlgES256A:
		if p.V != VersionV2 || len(autoKey) == 0 {
			return ResponseResult{}, ErrInvalid
		}
		pub, err := parseP256(autoKey)
		d := sha256.Sum256(msg)
		if err != nil || !ecdsa.VerifyASN1(pub, d[:], sig) {
			return ResponseResult{}, ErrInvalid
		}
		allowed = Approve
	case AlgHS256:
		if !hmac.Equal(sig, sum(k.Mac, msg)) {
			return ResponseResult{}, ErrInvalid
		}
		allowed = Deny
	default:
		return ResponseResult{}, ErrInvalid
	}
	wantV := p.V
	if wantV == 0 {
		wantV = Version
	}
	if wantV != Version && wantV != VersionV2 {
		return ResponseResult{}, ErrInvalid
	}
	b, err := decodeResponseBody(body, wantV)
	if err != nil || b.ID != p.ID || b.RequestHash != B64(p.Hash) || b.Decision != allowed {
		return ResponseResult{}, ErrInvalid
	}
	if res.Alg == AlgES256A {
		if len(p.Inputs) == 0 || b.Remember != 0 || b.AutoKey != "" {
			return ResponseResult{}, ErrInvalid
		}
		for _, in := range p.Inputs {
			if in.Saved == "" {
				return ResponseResult{}, ErrInvalid
			}
		}
	}
	if b.V == VersionV2 {
		if b.Remember != 0 {
			if res.Alg != AlgES256 || b.Decision != Approve || !hasSavedInput(p.Inputs) {
				return ResponseResult{}, ErrInvalid
			}
		}
		if b.AutoKey != "" {
			if res.Alg != AlgES256 || b.Decision != Approve {
				return ResponseResult{}, ErrInvalid
			}
			raw, err := UnB64(b.AutoKey)
			if err != nil {
				return ResponseResult{}, ErrInvalid
			}
			if _, err := parseP256(raw); err != nil {
				return ResponseResult{}, ErrInvalid
			}
		}
	}
	out := ResponseResult{Decision: b.Decision, Alg: res.Alg, Remember: b.Remember, AutoKey: b.AutoKey, DecidedAt: b.DecidedAt}
	if b.Decision == Deny || len(p.Inputs) == 0 {
		if b.EphPub != "" || b.Nonce != "" || b.CT != "" {
			return ResponseResult{}, ErrInvalid
		}
		return out, nil
	}
	if p.eph == nil {
		return ResponseResult{}, ErrInvalid
	}
	peer, err1 := UnB64(b.EphPub)
	nonce, err2 := UnB64(b.Nonce)
	ct, err3 := UnB64(b.CT)
	if err1 != nil || err2 != nil || err3 != nil {
		return ResponseResult{}, ErrInvalid
	}
	key, err := secretKey(p.eph, peer, p.Hash, p.eph.PublicKey().Bytes(), peer)
	if err != nil {
		return ResponseResult{}, ErrInvalid
	}
	plain, err := open(key, nonce, ct, secretAAD(p.Mailbox, p.ID))
	if err != nil {
		return ResponseResult{}, ErrInvalid
	}
	raw, err := unpad(plain)
	if err != nil {
		return ResponseResult{}, ErrInvalid
	}
	var values []*string // pointers so that a null value is rejected
	if json.Unmarshal(raw, &values) != nil || len(values) != len(p.Inputs) {
		return ResponseResult{}, ErrInvalid
	}
	out.Values = make([]string, len(values))
	for i, v := range values {
		if v == nil {
			return ResponseResult{}, ErrInvalid
		}
		out.Values[i] = *v
	}
	return out, nil
}
