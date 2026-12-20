package agent

import (
	"sort"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

type memEntry struct {
	value   []byte
	typ     string
	expires time.Time
	timer   *time.Timer
	id      uint64
}

// memoryStore keeps remembered values only in RAM. Keys are (mailbox, saved).
// Values are overwritten with zeros when removed.
type memoryStore struct {
	mu       sync.Mutex
	now      func() time.Time
	boxes    map[string]map[string]*memEntry
	nextID   uint64
	onChange func()
}

func (m *memoryStore) notify() {
	if m.onChange != nil {
		m.onChange()
	}
}

func newMemoryStore(now func() time.Time) *memoryStore {
	return &memoryStore{now: now, boxes: make(map[string]map[string]*memEntry)}
}

func (m *memoryStore) dropLocked(mailbox, saved string, e *memEntry) {
	if e.timer != nil {
		e.timer.Stop()
	}
	releaseBuffer(e.value)
	zeroBytes(e.value)
	box := m.boxes[mailbox]
	delete(box, saved)
	if len(box) == 0 {
		delete(m.boxes, mailbox)
	}
}

// Remember stores every input that names a saved value. Inputs without Saved
// are ignored. Expiration must be in the future and no more than 8 h away.
func (m *memoryStore) Remember(mailbox string, inputs []protocol.Input, values []string, expires time.Time) error {
	if mailbox == "" || len(inputs) != len(values) {
		return ErrInvalid
	}
	type pending struct {
		saved, typ, value string
	}
	var items []pending
	seen := make(map[string]pending)
	for i, in := range inputs {
		if in.Saved == "" {
			continue
		}
		if !savedNameRE.MatchString(in.Saved) || !validValueType(in.Type) || !utf8.ValidString(values[i]) {
			return ErrInvalid
		}
		if prev, ok := seen[in.Saved]; ok {
			if prev.typ != in.Type || prev.value != values[i] {
				return ErrInvalid
			}
			continue
		}
		p := pending{saved: in.Saved, typ: in.Type, value: values[i]}
		seen[in.Saved] = p
		items = append(items, p)
	}
	if len(items) == 0 {
		return ErrInvalid
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now()
	if !expires.After(now) || expires.After(now.Add(maxRemember)) {
		return ErrExpired
	}
	until := expires.Sub(now)
	for _, it := range items {
		box := m.boxes[mailbox]
		if box == nil {
			box = make(map[string]*memEntry)
			m.boxes[mailbox] = box
		}
		if old := box[it.saved]; old != nil {
			m.dropLocked(mailbox, it.saved, old)
			box = m.boxes[mailbox]
			if box == nil {
				box = make(map[string]*memEntry)
				m.boxes[mailbox] = box
			}
		}
		buf := []byte(it.value)
		protectBuffer(buf)
		m.nextID++
		id := m.nextID
		e := &memEntry{value: buf, typ: it.typ, expires: expires, id: id}
		mailboxKey, savedKey := mailbox, it.saved
		e.timer = time.AfterFunc(until, func() {
			m.mu.Lock()
			cur := m.boxes[mailboxKey][savedKey]
			if cur == nil || cur.id != id {
				m.mu.Unlock()
				return
			}
			m.dropLocked(mailboxKey, savedKey, cur)
			m.mu.Unlock()
			m.notify()
		})
		box[it.saved] = e
	}
	return nil
}

// Lookup returns all requested values only when every input names a saved,
// unexpired value of a compatible type. On any miss it returns ok=false and no
// partial values.
func (m *memoryStore) Lookup(mailbox string, inputs []protocol.Input) ([]string, bool, error) {
	if mailbox == "" || len(inputs) == 0 {
		return nil, false, nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now()
	box := m.boxes[mailbox]
	out := make([]string, len(inputs))
	for i, in := range inputs {
		if in.Saved == "" || !validValueType(in.Type) {
			return nil, false, nil
		}
		e := box[in.Saved]
		if e == nil {
			return nil, false, nil
		}
		if !now.Before(e.expires) {
			m.dropLocked(mailbox, in.Saved, e)
			return nil, false, nil
		}
		if !typeCompatible(e.typ, in.Type) {
			return nil, false, nil
		}
		out[i] = string(e.value)
	}
	return out, true, nil
}

// Forget removes the values of one mailbox, or all mailboxes when mailbox is "".
func (m *memoryStore) Forget(mailbox string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if mailbox == "" {
		m.clearLocked()
		return
	}
	box := m.boxes[mailbox]
	for saved, e := range box {
		m.dropLocked(mailbox, saved, e)
	}
	delete(m.boxes, mailbox)
}

// Clear removes every remembered value.
func (m *memoryStore) Clear() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.clearLocked()
}

func (m *memoryStore) clearLocked() {
	for mailbox, box := range m.boxes {
		for saved, e := range box {
			m.dropLocked(mailbox, saved, e)
		}
	}
	m.boxes = make(map[string]map[string]*memEntry)
}

// Snapshot returns the number of remembered entries and the sorted unique
// saved names, never any value.
func (m *memoryStore) Snapshot() (int, []string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now()
	count := 0
	names := make(map[string]bool)
	for mailbox, box := range m.boxes {
		for saved, e := range box {
			if !now.Before(e.expires) {
				m.dropLocked(mailbox, saved, e)
				continue
			}
			count++
			names[saved] = true
		}
	}
	out := make([]string, 0, len(names))
	for n := range names {
		out = append(out, n)
	}
	sort.Strings(out)
	return count, out
}
