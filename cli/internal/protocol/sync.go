package protocol

import (
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"slices"
	"strconv"
	"unicode/utf8"
)

const (
	SyncSet    = "set"
	SyncDelete = "delete"
	MaxSyncOps = 32

	// SyncFromPC and SyncFromPhone are the two directions of vault sync.
	SyncFromPC    = "pc"
	SyncFromPhone = "phone"

	// MaxCatalog is the most entries a phone catalog may list. 200 entries of
	// the longest shape still fit in one sync box.
	MaxCatalog = 200
	// CatalogAutoNone means the credential has no automatic rule that would
	// answer now; CatalogAutoForever, a rule without expiry. Any other
	// CatalogEntry.Auto is the rule's expiry in Unix milliseconds.
	CatalogAutoNone    = 0
	CatalogAutoForever = -1
	maxCatalogAuto     = 1 << 53 // what a JSON number carries exactly
)

// SyncMessage is what the Worker stores and forwards: one batch of vault
// changes in one direction.
type SyncMessage struct {
	Seq   int64  `json:"seq"`
	Nonce string `json:"nonce"`
	Box   string `json:"box"`
}

// SyncOp is one change. Value is only present in a "set" whose values were
// decrypted; it never travels outside the inner ciphertext.
type SyncOp struct {
	Op    string `json:"op"`
	Name  string `json:"name"`
	Type  string `json:"type"`
	Value string `json:"-"`
}

// CatalogEntry says that the phone has a credential of this name and type, and
// whether an automatic rule would answer for it. Never the value.
type CatalogEntry struct {
	Name string `json:"name"`
	Type string `json:"type"`
	Auto int64  `json:"auto"`
}

type syncBody struct {
	V     int      `json:"v"`
	Seq   int64    `json:"seq"`
	Seen  *int64   `json:"seen"`
	Key   string   `json:"key"`
	To    string   `json:"to"`
	Ops   []SyncOp `json:"ops"`
	Eph   string   `json:"eph"`
	Nonce string   `json:"nonce"`
	CT    string   `json:"ct"`
	// Cat is optional and only in messages from the phone. A decoder that does
	// not know it ignores it; the signature and the box cover its bytes.
	Cat *[]CatalogEntry `json:"cat,omitempty"`
}

// SyncBatch is an authenticated message. Its values stay encrypted until
// OpenValues is called with the recipient's private key.
type SyncBatch struct {
	Seq int64
	// Seen is the last batch from the other side the sender had when it made
	// this one: what came later, it did not know about.
	Seen int64
	// Key is the sender's X25519 public key, the one to encrypt values to.
	Key []byte
	// To is the recipient's key the sender knew, or empty if it had none.
	To  []byte
	Ops []SyncOp
	// Signed tells that a phone message carries a fingerprint signature. It is
	// always true for messages from the PC.
	Signed bool
	// HasCatalog tells that a phone message carried "cat", even an empty one;
	// Catalog is then the validated list, sorted by name.
	HasCatalog bool
	Catalog    []CatalogEntry

	mailbox, dir   string
	eph, nonce, ct []byte
}

func syncKeyFor(root []byte, mailbox string) ([]byte, error) {
	return hkdf.Key(sha256.New, root, []byte(mailbox), prefix+"sync", 32)
}

func syncAAD(mailbox, dir string, seq int64) []byte {
	return LP([]byte(prefix+"sync-box"), []byte(mailbox), []byte(dir), []byte(strconv.FormatInt(seq, 10)))
}

// SyncMsg is what each side signs: the exact bytes of the body.
func SyncMsg(mailbox, dir string, body []byte) []byte {
	return LP([]byte(prefix+"sync"), []byte(mailbox), []byte(dir), body)
}

// syncValuesAAD ties the encrypted values to the names they belong to.
func syncValuesAAD(mailbox, dir string, seq int64, key, to []byte, ops []SyncOp) []byte {
	out := LP([]byte(prefix+"sync-values"), []byte(mailbox), []byte(dir), []byte(strconv.FormatInt(seq, 10)), key, to)
	for _, o := range ops {
		out = append(out, LP([]byte(o.Op), []byte(o.Name), []byte(o.Type))...)
	}
	return out
}

func syncValuesKey(priv *ecdh.PrivateKey, peer, to, eph []byte) ([]byte, error) {
	pub, err := ecdh.X25519().NewPublicKey(peer)
	if err != nil {
		return nil, ErrInvalid
	}
	z, err := priv.ECDH(pub) // rejects the all-zero shared secret
	if err != nil {
		return nil, ErrInvalid
	}
	defer clear(z)
	return hkdf.Key(sha256.New, z, nil, string(LP([]byte(prefix+"sync-values-key"), to, eph)), 32)
}

func validSyncOps(ops []SyncOp) (sets int, ok bool) {
	if ops == nil || len(ops) > MaxSyncOps {
		return 0, false
	}
	seen := map[string]bool{}
	for _, o := range ops {
		if !savedRE.MatchString(o.Name) || seen[o.Name] {
			return 0, false
		}
		seen[o.Name] = true
		switch {
		case o.Op == SyncSet && (o.Type == TypeSecret || o.Type == TypeText):
			sets++
		case o.Op == SyncDelete && o.Type == "":
		default:
			return 0, false
		}
	}
	return sets, true
}

// validCatalog checks a phone catalog: at most MaxCatalog entries, strictly
// sorted by name (so without repeats), saved names, known types and a sane auto.
func validCatalog(cat []CatalogEntry) bool {
	if len(cat) > MaxCatalog {
		return false
	}
	for i, e := range cat {
		if !savedRE.MatchString(e.Name) || (i > 0 && cat[i-1].Name >= e.Name) ||
			(e.Type != TypeSecret && e.Type != TypeText) ||
			e.Auto < CatalogAutoForever || e.Auto > maxCatalogAuto {
			return false
		}
	}
	return true
}

func syncValues(ops []SyncOp) ([]byte, error) {
	values := []string{}
	for _, o := range ops {
		if o.Op != SyncSet {
			continue
		}
		if o.Value == "" || !utf8.ValidString(o.Value) {
			return nil, ErrInvalid
		}
		values = append(values, o.Value)
	}
	return json.Marshal(values)
}

// SplitSyncOps groups the changes in batches that fit in one message. Values
// that can never be sent (empty or too long) are returned apart.
func SplitSyncOps(ops []SyncOp) (batches [][]SyncOp, rejected []string) {
	var cur []SyncOp
	size := 2
	for _, o := range ops {
		n := 0
		if o.Op == SyncSet {
			raw, err := syncValues([]SyncOp{o})
			n = len(raw) // counts the brackets too: never underestimates
			clear(raw)
			if err != nil || n > MaxValues {
				rejected = append(rejected, o.Name)
				continue
			}
		}
		if len(cur) == MaxSyncOps || (len(cur) > 0 && size+n > MaxValues) {
			batches, cur, size = append(batches, cur), nil, 2
		}
		cur = append(cur, o)
		size += n
	}
	if len(cur) > 0 {
		batches = append(batches, cur)
	}
	return batches, rejected
}

// SealSyncPC encrypts and signs a batch from the PC. to is the phone's key, or
// empty for a greeting without changes.
func SealSyncPC(k Keys, pc ed25519.PrivateKey, mailbox string, seq, seen int64, key, to []byte, ops []SyncOp) (SyncMessage, error) {
	eph, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return SyncMessage{}, err
	}
	sign := func(msg []byte) ([]byte, error) { return ed25519.Sign(pc, msg), nil }
	return sealSync(k, SyncFromPC, mailbox, seq, seen, key, to, ops, eph, randomBytes(12), randomBytes(12), nil, sign)
}

// sealSync is shared by both directions. A nil sign leaves the message without
// a signature, which only a phone batch without values may do. A non-nil cat
// (even empty) adds the phone's catalog, which only phone messages may carry.
func sealSync(k Keys, dir, mailbox string, seq, seen int64, key, to []byte, ops []SyncOp, eph *ecdh.PrivateKey, valuesNonce, boxNonce []byte, cat []CatalogEntry, sign func([]byte) ([]byte, error)) (SyncMessage, error) {
	if ops == nil {
		ops = []SyncOp{}
	}
	sets, ok := validSyncOps(ops)
	if !ok || seq <= 0 || seen < 0 || len(key) != 32 || (len(to) != 32 && (len(to) != 0 || len(ops) > 0)) {
		return SyncMessage{}, ErrInvalid
	}
	b := syncBody{V: Version, Seq: seq, Seen: &seen, Key: B64(key), To: B64(to), Ops: ops}
	if cat != nil { // present even if empty
		if dir != SyncFromPhone || !validCatalog(cat) {
			return SyncMessage{}, ErrInvalid
		}
		b.Cat = &cat
	}
	if sets > 0 {
		raw, err := syncValues(ops)
		if err != nil {
			return SyncMessage{}, err
		}
		defer clear(raw)
		plain, err := pad(raw)
		if err != nil {
			return SyncMessage{}, err
		}
		defer clear(plain)
		vk, err := syncValuesKey(eph, to, to, eph.PublicKey().Bytes())
		if err != nil {
			return SyncMessage{}, err
		}
		defer clear(vk)
		ct, err := seal(vk, valuesNonce, plain, syncValuesAAD(mailbox, dir, seq, key, to, ops))
		if err != nil {
			return SyncMessage{}, err
		}
		b.Eph, b.Nonce, b.CT = B64(eph.PublicKey().Bytes()), B64(valuesNonce), B64(ct)
	}
	body, err := json.Marshal(b)
	if err != nil {
		return SyncMessage{}, err
	}
	return sealBody(k, dir, mailbox, seq, body, boxNonce, sign)
}

// sealBody signs the exact body bytes (if sign is not nil) and puts them in
// the box. Tests use it to build bodies that sealSync would refuse.
func sealBody(k Keys, dir, mailbox string, seq int64, body, boxNonce []byte, sign func([]byte) ([]byte, error)) (SyncMessage, error) {
	var sig []byte
	if sign != nil {
		var err error
		if sig, err = sign(SyncMsg(mailbox, dir, body)); err != nil {
			return SyncMessage{}, err
		}
	}
	plain, err := json.Marshal(signedBox{P: B64(body), S: B64(sig)})
	if err != nil {
		return SyncMessage{}, err
	}
	box, err := seal(k.Sync, boxNonce, plain, syncAAD(mailbox, dir, seq))
	if err != nil {
		return SyncMessage{}, err
	}
	return SyncMessage{Seq: seq, Nonce: B64(boxNonce), Box: B64(box)}, nil
}

// OpenSyncFromPhone authenticates a batch sent by the phone. Without the
// fingerprint signature it may only delete, and the caller must also check that
// Key is the one it already trusts.
func OpenSyncFromPhone(k Keys, phoneSPKI []byte, mailbox string, m SyncMessage) (*SyncBatch, error) {
	return openSync(k, SyncFromPhone, mailbox, m, func(msg, sig []byte, sets int) (bool, bool) {
		if len(sig) == 0 {
			return false, sets == 0
		}
		pub, err := parseP256(phoneSPKI)
		d := sha256.Sum256(msg)
		return true, err == nil && ecdsa.VerifyASN1(pub, d[:], sig)
	})
}

// OpenSyncFromPC is the phone side; the PC uses it only in tests.
func OpenSyncFromPC(k Keys, pcPub ed25519.PublicKey, mailbox string, m SyncMessage) (*SyncBatch, error) {
	return openSync(k, SyncFromPC, mailbox, m, func(msg, sig []byte, _ int) (bool, bool) {
		return true, len(pcPub) == ed25519.PublicKeySize && ed25519.Verify(pcPub, msg, sig)
	})
}

func openSync(k Keys, dir, mailbox string, m SyncMessage, verify func(msg, sig []byte, sets int) (signed, ok bool)) (*SyncBatch, error) {
	nonce, err1 := UnB64(m.Nonce)
	box, err2 := UnB64(m.Box)
	if err1 != nil || err2 != nil || m.Seq <= 0 {
		return nil, ErrInvalid
	}
	plain, err := open(k.Sync, nonce, box, syncAAD(mailbox, dir, m.Seq))
	if err != nil {
		return nil, ErrInvalid
	}
	var sb signedBox
	if json.Unmarshal(plain, &sb) != nil {
		return nil, ErrInvalid
	}
	body, err1 := UnB64(sb.P)
	sig, err2 := UnB64(sb.S)
	if err1 != nil || err2 != nil {
		return nil, ErrInvalid
	}
	var b syncBody
	if json.Unmarshal(body, &b) != nil || b.V != Version || b.Seq != m.Seq || b.Seen == nil || *b.Seen < 0 {
		return nil, ErrInvalid
	}
	sets, ok := validSyncOps(b.Ops)
	if !ok {
		return nil, ErrInvalid
	}
	out := &SyncBatch{Seq: b.Seq, Seen: *b.Seen, Ops: b.Ops, mailbox: mailbox, dir: dir}
	if b.Cat != nil {
		// A bad catalog makes the whole message invalid, like any other field.
		if dir != SyncFromPhone || !validCatalog(*b.Cat) {
			return nil, ErrInvalid
		}
		out.HasCatalog, out.Catalog = true, slices.Clone(*b.Cat)
	}
	if out.Signed, ok = verify(SyncMsg(mailbox, dir, body), sig, sets); !ok {
		return nil, ErrInvalid
	}
	for _, f := range []struct {
		dst  *[]byte
		src  string
		want bool
		size int
	}{
		{&out.Key, b.Key, true, 32},
		{&out.To, b.To, len(b.Ops) > 0 || b.To != "", 32},
		{&out.eph, b.Eph, sets > 0, 32},
		{&out.nonce, b.Nonce, sets > 0, 12},
		{&out.ct, b.CT, sets > 0, 0},
	} {
		raw, err := UnB64(f.src)
		if err != nil || (len(raw) > 0) != f.want || (f.want && f.size > 0 && len(raw) != f.size) {
			return nil, ErrInvalid
		}
		*f.dst = raw
	}
	return out, nil
}

// OpenValues decrypts the values of the "set" changes with the recipient's
// private key and returns all the changes, in order. All or nothing.
func (b *SyncBatch) OpenValues(priv *ecdh.PrivateKey) ([]SyncOp, error) {
	ops := append([]SyncOp{}, b.Ops...)
	if len(b.ct) == 0 {
		return ops, nil
	}
	own := priv.PublicKey().Bytes()
	if string(own) != string(b.To) {
		return nil, ErrInvalid
	}
	key, err := syncValuesKey(priv, b.eph, own, b.eph)
	if err != nil {
		return nil, ErrInvalid
	}
	defer clear(key)
	plain, err := open(key, b.nonce, b.ct, syncValuesAAD(b.mailbox, b.dir, b.Seq, b.Key, b.To, b.Ops))
	if err != nil {
		return nil, ErrInvalid
	}
	defer clear(plain)
	raw, err := unpad(plain)
	if err != nil {
		return nil, ErrInvalid
	}
	var values []*string
	if json.Unmarshal(raw, &values) != nil {
		return nil, ErrInvalid
	}
	next := 0
	for i := range ops {
		if ops[i].Op != SyncSet {
			continue
		}
		if next >= len(values) || values[next] == nil || *values[next] == "" {
			return nil, ErrInvalid
		}
		ops[i].Value = *values[next]
		next++
	}
	if next != len(values) {
		return nil, ErrInvalid
	}
	return ops, nil
}
