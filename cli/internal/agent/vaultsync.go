package agent

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"maps"
	"slices"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

const (
	syncSent = "sent" // the phone has this value
	syncSkip = "skip" // empty or too long to send
)

// vaultSync is the state of the sync with one phone. It lives inside the
// encrypted vault: values coming from the phone can only be read with it open.
type vaultSync struct {
	Mailbox string `json:"mailbox"`
	// Priv is this vault's X25519 key.
	Priv []byte `json:"priv"`
	// Phone is the phone's key, accepted only with its fingerprint signature.
	Phone []byte `json:"phone,omitempty"`
	// Greeted means the phone was sent this vault's key.
	Greeted bool `json:"greeted,omitempty"`
	// Seq is the last batch sent and Ack the last one received.
	Seq int64 `json:"seq,omitempty"`
	Ack int64 `json:"ack,omitempty"`
	// Gone are deletions already sent, with their batch, until the phone shows
	// it has seen them.
	Gone map[string]int64 `json:"gone,omitempty"`
	// Catalog is the last list of credentials the phone said it has, and
	// CatalogSeq the batch it came in (0 if none came yet). Names and types
	// only; it lives in the vault like the rest of the sync state.
	Catalog    []protocol.CatalogEntry `json:"catalog,omitempty"`
	CatalogSeq int64                   `json:"catalogSeq,omitempty"`
}

func (s *vaultSync) valid() bool {
	_, err := ecdh.X25519().NewPrivateKey(s.Priv)
	return err == nil && (len(s.Phone) == 0 || len(s.Phone) == 32) && s.Seq >= 0 && s.Ack >= 0
}

func (s *vaultSync) key() *ecdh.PrivateKey {
	k, err := ecdh.X25519().NewPrivateKey(s.Priv)
	if err != nil {
		panic("agent: vault sync key not validated") // valid() runs when reading
	}
	return k
}

// syncSummary is the non-secret state shown to the person.
type syncSummary struct {
	mailbox string
	active  bool // the phone accepted syncing with this vault
	pending int
}

func (d *vaultData) summary() syncSummary {
	s := syncSummary{pending: len(d.Deleted)}
	if d.Sync != nil {
		s.mailbox, s.active = d.Sync.Mailbox, len(d.Sync.Phone) > 0
	}
	for _, e := range d.Entries {
		if e.Sync == "" {
			s.pending++
		}
	}
	return s
}

func (d *vaultData) find(name string) int {
	return slices.IndexFunc(d.Entries, func(e vaultEntryJSON) bool { return e.Name == name })
}

func (d *vaultData) forgetDeletion(name string) {
	d.Deleted = slices.DeleteFunc(d.Deleted, func(n string) bool { return n == name })
}

// set adds or replaces an entry. The last change of a name wins over a deletion
// that was waiting.
func (d *vaultData) set(e vaultEntryJSON) {
	d.forgetDeletion(e.Name)
	if i := d.find(e.Name); i >= 0 {
		d.Entries[i] = e
		return
	}
	d.Entries = append(d.Entries, e)
}

func (d *vaultData) remove(name string) {
	d.forgetDeletion(name)
	if i := d.find(name); i >= 0 {
		d.Entries = slices.Delete(d.Entries, i, i+1)
	}
}

// resetSent forgets what the phone has, so that everything is sent again.
func (d *vaultData) resetSent() {
	d.Deleted, d.Sync.Gone = nil, nil
	for i := range d.Entries {
		d.Entries[i].Sync, d.Entries[i].SyncSeq = "", 0
	}
}

// startSync prepares the state for this pairing. Another pairing is another
// phone: it starts over with a new key and knows nothing of this vault.
func (d *vaultData) startSync(mailbox string) error {
	if d.Sync != nil && d.Sync.Mailbox == mailbox {
		return nil
	}
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	d.Sync = &vaultSync{Mailbox: mailbox, Priv: key.Bytes()}
	d.resetSent()
	return nil
}

// outgoing returns the next batch for the phone. ok is false when there is
// nothing to send; a batch without changes is the greeting. Values that can
// never be sent are marked on the way.
func (d *vaultData) outgoing() (ops []protocol.SyncOp, ok bool) {
	if len(d.Sync.Phone) == 0 {
		return nil, !d.Sync.Greeted
	}
	for _, name := range d.Deleted {
		ops = append(ops, protocol.SyncOp{Op: protocol.SyncDelete, Name: name})
	}
	for _, e := range d.Entries {
		if e.Sync == "" {
			ops = append(ops, protocol.SyncOp{Op: protocol.SyncSet, Name: e.Name, Type: e.Type, Value: e.Value})
		}
	}
	batches, rejected := protocol.SplitSyncOps(ops)
	for _, name := range rejected {
		d.Entries[d.find(name)].Sync = syncSkip
	}
	if len(batches) == 0 {
		return nil, false
	}
	return batches[0], true
}

// nextSeq grows even if the vault is created again, because it follows the clock.
func (s *vaultSync) nextSeq(now time.Time) int64 { return max(s.Seq+1, now.UnixMilli()) }

// delivered records a batch the Worker accepted. The vault may have changed
// meanwhile: only what is still the same counts as sent.
func (d *vaultData) delivered(seq int64, ops []protocol.SyncOp) {
	if len(ops) == 0 {
		d.Sync.Greeted = true
		return
	}
	for _, op := range ops {
		i := d.find(op.Name)
		switch {
		case op.Op == protocol.SyncDelete:
			d.forgetDeletion(op.Name)
			if d.Sync.Gone == nil {
				d.Sync.Gone = map[string]int64{}
			}
			d.Sync.Gone[op.Name] = seq
		case i < 0: // deleted while it was being sent
			if !slices.Contains(d.Deleted, op.Name) {
				d.Deleted = append(d.Deleted, op.Name)
			}
		case d.Entries[i].Value == op.Value && d.Entries[i].Type == op.Type:
			d.Entries[i].Sync, d.Entries[i].SyncSeq = syncSent, seq
		}
	}
}

// newer tells whether this vault changed the name after what the phone had seen.
// That change wins: the phone gets it, and there the person decides.
func (d *vaultData) newer(name string, seen int64) bool {
	if i := d.find(name); i >= 0 {
		return d.Entries[i].Sync != syncSent || d.Entries[i].SyncSeq > seen
	}
	return slices.Contains(d.Deleted, name) || d.Sync.Gone[name] > seen
}

// receive applies a batch from the phone. One that cannot be verified is
// skipped, never retried: the Worker could be repeating or altering it.
func (d *vaultData) receive(k protocol.Keys, phoneSPKI []byte, m protocol.SyncMessage) (applied bool) {
	if m.Seq <= d.Sync.Ack {
		return false
	}
	batch, err := protocol.OpenSyncFromPhone(k, phoneSPKI, d.Sync.Mailbox, m)
	if err != nil {
		// Without authentication not even the order number can be trusted.
		return false
	}
	d.Sync.Ack = batch.Seq
	priv := d.Sync.key()
	if !bytes.Equal(batch.To, priv.PublicKey().Bytes()) {
		return false
	}
	newKey := !bytes.Equal(batch.Key, d.Sync.Phone)
	if newKey && !batch.Signed {
		return false
	}
	ops, err := batch.OpenValues(priv)
	if err != nil {
		return false
	}
	if newKey {
		d.Sync.Phone = batch.Key
		d.Sync.Catalog, d.Sync.CatalogSeq = nil, 0 // a list of another phone key
		d.resetSent()
	}
	if batch.HasCatalog && batch.Seq > d.Sync.CatalogSeq {
		d.Sync.Catalog, d.Sync.CatalogSeq = batch.Catalog, batch.Seq
	}
	for _, op := range ops {
		if d.newer(op.Name, batch.Seen) {
			continue
		}
		if op.Op == protocol.SyncDelete {
			d.remove(op.Name)
			continue
		}
		d.set(vaultEntryJSON{Name: op.Name, Type: op.Type, Value: op.Value, Sync: syncSent})
	}
	maps.DeleteFunc(d.Sync.Gone, func(_ string, seq int64) bool { return seq <= batch.Seen })
	return true
}

// Resend marks values to be sent to the phone again. Requires an open vault.
func (v *vaultStore) Resend(names []string) error {
	if len(names) == 0 {
		return ErrInvalid
	}
	return v.update(func(data *vaultData) error {
		for _, name := range names {
			i := data.find(name)
			if i < 0 {
				return ErrNotFound
			}
			data.Entries[i].Sync = ""
		}
		return nil
	})
}

// Catalog returns what the phone said it has. Requires an open vault.
func (v *vaultStore) Catalog() (PhoneCatalog, error) {
	data, err := v.read()
	if err != nil {
		return PhoneCatalog{}, err
	}
	if data.Sync == nil {
		return PhoneCatalog{}, nil
	}
	return PhoneCatalog{
		Active:   len(data.Sync.Phone) > 0,
		Received: data.Sync.CatalogSeq > 0,
		Entries:  data.Sync.Catalog,
	}, nil
}
