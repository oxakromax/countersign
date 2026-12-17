package protocol

import (
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/binary"
	"fmt"
	"unicode"
	"unicode/utf8"
)

const maxDeviceName = 64

// PairOffer is what the phone uploads after scanning the QR code.
type PairOffer struct {
	SPKI   string `json:"spki"`
	EphPub string `json:"ephPub"`
	Name   string `json:"name"`
	MAC    string `json:"mac"`
}

// PairReveal is what the PC publishes once it has fixed the phone's offer.
type PairReveal struct {
	SigPub string `json:"sigPub"`
	EphPub string `json:"ephPub"`
	Nonce  string `json:"nonce"`
	Name   string `json:"name"`
}

// Paired is the result both sides must agree on. Root replaces the QR secret: pass it to DeriveKeys.
type Paired struct {
	Root []byte
	SAS  string
}

// PCPairing holds the PC side of one pairing attempt.
type PCPairing struct {
	mailbox  string
	secret   []byte
	sigPub   ed25519.PublicKey
	eph      *ecdh.PrivateKey
	nonce    []byte
	name     string
	accepted bool
}

func NewPCPairing(mailbox string, sigPub ed25519.PublicKey, name string) (*PCPairing, error) {
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	return newPCPairing(mailbox, randomBytes(32), sigPub, eph, randomBytes(32), name)
}

func newPCPairing(mailbox string, secret []byte, sigPub ed25519.PublicKey, eph *ecdh.PrivateKey, nonce []byte, name string) (*PCPairing, error) {
	if len(secret) != 32 || len(nonce) != 32 || len(sigPub) != ed25519.PublicKeySize || !ValidDeviceName(name) {
		return nil, ErrInvalid
	}
	return &PCPairing{mailbox: mailbox, secret: secret, sigPub: sigPub, eph: eph, nonce: nonce, name: name}, nil
}

// Secret and Commit travel only in the QR code.
func (p *PCPairing) Secret() []byte { return p.secret }

func (p *PCPairing) Commit() []byte {
	return pairCommit(p.sigPub, p.eph.PublicKey().Bytes(), p.nonce, p.name)
}

// Accept fixes the phone's offer. It works once: a second offer is always rejected, because the
// code is only meaningful if the offer was fixed before the nonce was revealed.
func (p *PCPairing) Accept(o PairOffer) (Paired, error) {
	if p.accepted {
		return Paired{}, ErrInvalid
	}
	spki, err1 := UnB64(o.SPKI)
	peer, err2 := UnB64(o.EphPub)
	mac, err3 := UnB64(o.MAC)
	if err1 != nil || err2 != nil || err3 != nil || !ValidDeviceName(o.Name) {
		return Paired{}, ErrInvalid
	}
	t := pairTranscript(p.mailbox, p.Commit(), spki, peer, o.Name)
	kPair, _, err := DerivePairKeys(p.secret, p.mailbox)
	if err != nil || !hmac.Equal(mac, sum(kPair, t)) {
		return Paired{}, ErrInvalid
	}
	if _, err := parseP256(spki); err != nil {
		return Paired{}, ErrInvalid
	}
	out, err := finishPairing(p.secret, p.eph, peer, t, p.nonce)
	if err != nil {
		return Paired{}, ErrInvalid
	}
	p.accepted = true
	return out, nil
}

// Reveal fails until an offer has been accepted.
func (p *PCPairing) Reveal() (PairReveal, error) {
	if !p.accepted {
		return PairReveal{}, ErrInvalid
	}
	return PairReveal{SigPub: B64(p.sigPub), EphPub: B64(p.eph.PublicKey().Bytes()), Nonce: B64(p.nonce), Name: p.name}, nil
}

// DerivePairKeys returns the MAC key and the Worker token that are valid only while pairing.
func DerivePairKeys(secret []byte, mailbox string) (kPair []byte, pairToken string, err error) {
	if len(secret) != 32 {
		return nil, "", ErrInvalid
	}
	kPair, err = hkdf.Key(sha256.New, secret, []byte(mailbox), prefix+"pair-mac", 32)
	if err != nil {
		return nil, "", err
	}
	tok, err := hkdf.Key(sha256.New, secret, []byte(mailbox), prefix+"pair-token", 32)
	if err != nil {
		return nil, "", err
	}
	return kPair, B64(tok), nil
}

// ValidDeviceName accepts 1 to 64 printable characters, so a name cannot forge terminal output.
func ValidDeviceName(s string) bool {
	if s == "" || !utf8.ValidString(s) || utf8.RuneCountInString(s) > maxDeviceName {
		return false
	}
	for _, r := range s {
		if !unicode.IsPrint(r) {
			return false
		}
	}
	return true
}

func pairCommit(sigPub, ephPub, nonce []byte, name string) []byte {
	h := sha256.Sum256(LP([]byte(prefix+"pair-commit"), sigPub, ephPub, nonce, []byte(name)))
	return h[:]
}

func pairTranscript(mailbox string, commit, spki, phoneEph []byte, phoneName string) []byte {
	h := sha256.Sum256(LP([]byte(prefix+"pair"), []byte(mailbox), commit, spki, phoneEph, []byte(phoneName)))
	return h[:]
}

func finishPairing(secret []byte, mine *ecdh.PrivateKey, peer, transcript, nonce []byte) (Paired, error) {
	pub, err := ecdh.X25519().NewPublicKey(peer)
	if err != nil {
		return Paired{}, ErrInvalid
	}
	z, err := mine.ECDH(pub) // rejects the all-zero shared secret
	if err != nil {
		return Paired{}, ErrInvalid
	}
	root, err := hkdf.Key(sha256.New, append(append([]byte{}, secret...), z...), transcript, prefix+"root", 32)
	if err != nil {
		return Paired{}, err
	}
	h := sha256.Sum256(LP([]byte(prefix+"sas"), transcript, nonce))
	return Paired{Root: root, SAS: fmt.Sprintf("%06d", binary.BigEndian.Uint32(h[:4])%1000000)}, nil
}

func parseP256(spki []byte) (*ecdsa.PublicKey, error) {
	k, err := x509.ParsePKIXPublicKey(spki)
	if err != nil {
		return nil, ErrInvalid
	}
	p, ok := k.(*ecdsa.PublicKey)
	if !ok || p.Curve != elliptic.P256() {
		return nil, ErrInvalid
	}
	return p, nil
}
