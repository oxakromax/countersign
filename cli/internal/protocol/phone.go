package protocol

import (
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/json"
	"time"
)

// SimulatedPhone answers requests in integration tests. The real phone keeps its key in Android Keystore.
type SimulatedPhone struct {
	Key     *ecdsa.PrivateKey
	Keys    Keys
	Mailbox string
}

func (s SimulatedPhone) Approve(r Request, hash []byte, values []string, now time.Time) (Response, error) {
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return Response{}, err
	}
	return s.approve(r, hash, values, now.Unix(), eph, randomBytes(12))
}

// ApproveV2 answers a v2 request with ES256, including remember and the
// current phAuto SPKI (or ""). It is used by tests and the simulated phone.
func (s SimulatedPhone) ApproveV2(r Request, hash []byte, values []string, now time.Time, remember int64, autoKey string) (Response, error) {
	if requestVersion(r) != VersionV2 {
		return Response{}, ErrInvalid
	}
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return Response{}, err
	}
	return s.approveFixed(r, hash, values, now.Unix(), eph, randomBytes(12), remember, autoKey, s.Key, AlgES256)
}

// ApproveAuto answers a request with ES256A signed by phAuto.
func (s SimulatedPhone) ApproveAuto(r Request, hash []byte, values []string, now time.Time, autoKey *ecdsa.PrivateKey) (Response, error) {
	if autoKey == nil {
		return Response{}, ErrInvalid
	}
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return Response{}, err
	}
	return s.approveFixed(r, hash, values, now.Unix(), eph, randomBytes(12), 0, "", autoKey, AlgES256A)
}

// approve is the fixed-parameter helper used by the v1 vectors.
func (s SimulatedPhone) approve(r Request, hash []byte, values []string, at int64, eph *ecdh.PrivateKey, nonce []byte) (Response, error) {
	return s.approveFixed(r, hash, values, at, eph, nonce, 0, "", s.Key, AlgES256)
}

func requestVersion(r Request) int {
	if r.V == 0 {
		return Version
	}
	return r.V
}

func (s SimulatedPhone) approveFixed(r Request, hash []byte, values []string, at int64, eph *ecdh.PrivateKey, nonce []byte, remember int64, autoKey string, signKey *ecdsa.PrivateKey, alg string) (Response, error) {
	version := requestVersion(r)
	b := ResponseBody{V: version, ID: r.ID, RequestHash: B64(hash), Decision: Approve, DecidedAt: at}
	if version == VersionV2 {
		b.Remember, b.AutoKey = remember, autoKey
	}
	if len(r.Inputs) > 0 {
		pcEph, err := UnB64(r.EphPub)
		if err != nil {
			return Response{}, ErrInvalid
		}
		mine := eph.PublicKey().Bytes()
		key, err := secretKey(eph, pcEph, hash, pcEph, mine)
		if err != nil {
			return Response{}, err
		}
		raw, err := json.Marshal(values)
		if err != nil {
			return Response{}, err
		}
		plain, err := pad(raw)
		if err != nil {
			return Response{}, err
		}
		ct, err := seal(key, nonce, plain, secretAAD(s.Mailbox, r.ID))
		if err != nil {
			return Response{}, err
		}
		b.EphPub, b.Nonce, b.CT = B64(mine), B64(nonce), B64(ct)
	}
	body, err := json.Marshal(b)
	if err != nil {
		return Response{}, err
	}
	d := sha256.Sum256(ResponseMsg(s.Mailbox, r.ID, hash, body))
	sig, err := ecdsa.SignASN1(rand.Reader, signKey, d[:])
	return Response{Body: B64(body), Alg: alg, Sig: B64(sig)}, err
}

func (s SimulatedPhone) Deny(r Request, hash []byte, now time.Time) (Response, error) {
	body, err := json.Marshal(ResponseBody{V: requestVersion(r), ID: r.ID, RequestHash: B64(hash), Decision: Deny, DecidedAt: now.Unix()})
	return Response{Body: B64(body), Alg: AlgHS256, Sig: B64(sum(s.Keys.Mac, ResponseMsg(s.Mailbox, r.ID, hash, body)))}, err
}

// SimulatedPairing is the phone side of a pairing, for tests.
type SimulatedPairing struct {
	Offer      PairOffer
	mailbox    string
	secret     []byte
	commit     []byte
	eph        *ecdh.PrivateKey
	transcript []byte
}

func NewSimulatedPairing(mailbox string, secret, commit []byte, key *ecdsa.PrivateKey, name string) (*SimulatedPairing, error) {
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	spki, err := x509.MarshalPKIXPublicKey(&key.PublicKey)
	if err != nil {
		return nil, err
	}
	return newSimulatedPairing(mailbox, secret, commit, spki, eph, name)
}

func newSimulatedPairing(mailbox string, secret, commit, spki []byte, eph *ecdh.PrivateKey, name string) (*SimulatedPairing, error) {
	kPair, _, err := DerivePairKeys(secret, mailbox)
	if err != nil {
		return nil, err
	}
	mine := eph.PublicKey().Bytes()
	t := pairTranscript(mailbox, commit, spki, mine, name)
	return &SimulatedPairing{Offer: PairOffer{SPKI: B64(spki), EphPub: B64(mine), Name: name, MAC: B64(sum(kPair, t))},
		mailbox: mailbox, secret: secret, commit: commit, eph: eph, transcript: t}, nil
}

// Finish checks the reveal against the commitment scanned from the QR code.
func (s *SimulatedPairing) Finish(r PairReveal) (Paired, error) {
	sigPub, err1 := UnB64(r.SigPub)
	ephPub, err2 := UnB64(r.EphPub)
	nonce, err3 := UnB64(r.Nonce)
	if err1 != nil || err2 != nil || err3 != nil || len(sigPub) != 32 || len(ephPub) != 32 || len(nonce) != 32 ||
		!ValidDeviceName(r.Name) || !hmac.Equal(s.commit, pairCommit(sigPub, ephPub, nonce, r.Name)) {
		return Paired{}, ErrInvalid
	}
	return finishPairing(s.secret, s.eph, ephPub, s.transcript, nonce)
}

// SealSync sends a batch of vault changes as the phone does. Without sign it
// carries no fingerprint signature.
func (s SimulatedPhone) SealSync(seq, seen int64, key, to []byte, ops []SyncOp, sign bool) (SyncMessage, error) {
	return s.SealSyncCatalog(seq, seen, key, to, ops, nil, sign)
}

// SealSyncCatalog is SealSync with the phone's catalog; nil sends none.
func (s SimulatedPhone) SealSyncCatalog(seq, seen int64, key, to []byte, ops []SyncOp, cat []CatalogEntry, sign bool) (SyncMessage, error) {
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return SyncMessage{}, err
	}
	var signer func([]byte) ([]byte, error)
	if sign {
		signer = func(msg []byte) ([]byte, error) {
			d := sha256.Sum256(msg)
			return ecdsa.SignASN1(rand.Reader, s.Key, d[:])
		}
	}
	return sealSync(s.Keys, SyncFromPhone, s.Mailbox, seq, seen, key, to, ops, eph, randomBytes(12), randomBytes(12), cat, signer)
}
