package protocol

import (
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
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

func (s SimulatedPhone) approve(r Request, hash []byte, values []string, at int64, eph *ecdh.PrivateKey, nonce []byte) (Response, error) {
	b := ResponseBody{V: Version, ID: r.ID, RequestHash: B64(hash), Decision: Approve, DecidedAt: at}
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
	sig, err := ecdsa.SignASN1(rand.Reader, s.Key, d[:])
	return Response{Body: B64(body), Alg: AlgES256, Sig: B64(sig)}, err
}

func (s SimulatedPhone) Deny(r Request, hash []byte, now time.Time) (Response, error) {
	body, err := json.Marshal(ResponseBody{V: Version, ID: r.ID, RequestHash: B64(hash), Decision: Deny, DecidedAt: now.Unix()})
	return Response{Body: B64(body), Alg: AlgHS256, Sig: B64(sum(s.Keys.Mac, ResponseMsg(s.Mailbox, r.ID, hash, body)))}, err
}
