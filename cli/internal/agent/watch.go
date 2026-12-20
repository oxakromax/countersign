package agent

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"sort"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

const (
	maxWatches       = 4
	defaultWatchPing = 30 * time.Second
)

// watchConn is one long-lived `watch` connection from the desktop app.
type watchConn struct {
	conn   net.Conn
	events chan Event
	done   chan struct{}
	once   sync.Once
}

func (w *watchConn) enqueue(ev Event) bool {
	select {
	case w.events <- ev:
		return true
	default:
		return false
	}
}

func (w *watchConn) stop() {
	w.once.Do(func() {
		close(w.done)
		_ = w.conn.Close()
	})
}

type guiResult struct {
	dec      LocalDecision
	err      error
	fallback bool
}

// guiPending is a local request waiting for a decision from the desktop app.
type guiPending struct {
	id        string
	req       LocalRequest
	fromVault []bool
	result    chan guiResult
	timer     *time.Timer
}

func newPendingID() (string, error) {
	b, err := randomBytes(16)
	if err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

func cloneLocalRequest(req LocalRequest) LocalRequest {
	cp := req
	cp.Command = append([]string{}, req.Command...)
	if cp.Command == nil {
		cp.Command = []string{}
	}
	cp.Inputs = append([]protocol.Input{}, req.Inputs...)
	if cp.Inputs == nil {
		cp.Inputs = []protocol.Input{}
	}
	return cp
}

// addWatch registers a watch connection and queues its initial status and
// pending events. It returns nil when the maximum is already reached.
func (s *Server) addWatch(conn net.Conn) *watchConn {
	s.watchMu.Lock()
	defer s.watchMu.Unlock()
	if len(s.watches) >= maxWatches {
		return nil
	}
	pendingCount := len(s.pending)
	w := &watchConn{
		conn:   conn,
		events: make(chan Event, 64+pendingCount),
		done:   make(chan struct{}),
	}
	st := s.status()
	w.enqueue(Event{Event: "status", Status: &st})
	for _, p := range s.sortedPendingLocked() {
		w.enqueue(s.pendingEventLocked(p))
	}
	s.watches[w] = struct{}{}
	return w
}

func (s *Server) sortedPendingLocked() []*guiPending {
	ids := make([]string, 0, len(s.pending))
	for id := range s.pending {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	out := make([]*guiPending, 0, len(ids))
	for _, id := range ids {
		out = append(out, s.pending[id])
	}
	return out
}

// pendingEventLocked builds the non-secret pending event and records the
// fromVault snapshot for later gui_decide validation.
func (s *Server) pendingEventLocked(p *guiPending) Event {
	entries, err := s.vault.entries()
	byName := make(map[string]vaultEntryJSON, len(entries))
	if err == nil {
		for _, e := range entries {
			byName[e.Name] = e
		}
	}
	info := PendingInfo{
		ID:        p.id,
		Reason:    p.req.Reason,
		Requester: p.req.Requester,
		Command:   append([]string{}, p.req.Command...),
		Cwd:       p.req.Cwd,
		Inputs:    make([]PendingInput, len(p.req.Inputs)),
	}
	if info.Command == nil {
		info.Command = []string{}
	}
	if !p.req.Expires.IsZero() {
		info.Expires = p.req.Expires.UTC().Format(time.RFC3339)
	} else {
		info.Expires = time.Time{}.UTC().Format(time.RFC3339)
	}
	if len(p.fromVault) != len(p.req.Inputs) {
		p.fromVault = make([]bool, len(p.req.Inputs))
	}
	for i, in := range p.req.Inputs {
		fromVault := false
		if in.Saved != "" {
			if e, ok := byName[in.Saved]; ok && typeCompatible(e.Type, in.Type) {
				fromVault = true
			}
		}
		p.fromVault[i] = fromVault
		info.Inputs[i] = PendingInput{
			Name:      in.Name,
			Label:     in.Label,
			Type:      in.Type,
			Saved:     in.Saved,
			FromVault: fromVault,
		}
	}
	return Event{Event: "pending", Pending: &info}
}

// emitLocked queues ev on every watch connection. A client that cannot keep
// up is removed. If removing it leaves no watchers, every pending request is
// detached for the zenity/unavailable fallback.
func (s *Server) emitLocked(ev Event) (removed []*watchConn, fallback []*guiPending) {
	for w := range s.watches {
		if !w.enqueue(ev) {
			delete(s.watches, w)
			removed = append(removed, w)
		}
	}
	if len(removed) > 0 && len(s.watches) == 0 {
		fallback = s.takePendingLocked()
	}
	return removed, fallback
}

func (s *Server) finishDetached(removed []*watchConn, fallback []*guiPending) {
	for _, w := range removed {
		w.stop()
	}
	for _, p := range fallback {
		select {
		case p.result <- guiResult{fallback: true}:
		default:
		}
	}
}

// emitStatus sends the new status and then re-sends every pending request:
// opening or closing the vault changes which inputs are fromVault, and the
// app replaces a pending request when it sees the same id again.
func (s *Server) emitStatus() {
	s.watchMu.Lock()
	st := s.status()
	removed, fallback := s.emitLocked(Event{Event: "status", Status: &st})
	if len(fallback) == 0 {
		for _, p := range s.sortedPendingLocked() {
			r, f := s.emitLocked(s.pendingEventLocked(p))
			removed = append(removed, r...)
			fallback = append(fallback, f...)
			if len(f) > 0 {
				break
			}
		}
	}
	s.watchMu.Unlock()
	s.finishDetached(removed, fallback)
}

func (s *Server) takePendingLocked() []*guiPending {
	if len(s.pending) == 0 {
		return nil
	}
	list := make([]*guiPending, 0, len(s.pending))
	for id, p := range s.pending {
		delete(s.pending, id)
		if p.timer != nil {
			p.timer.Stop()
		}
		list = append(list, p)
	}
	return list
}

func (s *Server) onWatchDisconnect(w *watchConn) {
	s.watchMu.Lock()
	_, present := s.watches[w]
	if present {
		delete(s.watches, w)
	}
	var fallback []*guiPending
	if present && len(s.watches) == 0 {
		fallback = s.takePendingLocked()
	}
	s.watchMu.Unlock()
	w.stop()
	s.finishDetached(nil, fallback)
}

func (s *Server) registerPending(req LocalRequest) (*guiPending, bool, error) {
	s.watchMu.Lock()
	if len(s.watches) == 0 {
		s.watchMu.Unlock()
		return nil, false, nil
	}
	var id string
	var err error
	for {
		id, err = newPendingID()
		if err != nil {
			s.watchMu.Unlock()
			return nil, true, err
		}
		if s.pending[id] == nil {
			break
		}
	}
	p := &guiPending{
		id:        id,
		req:       cloneLocalRequest(req),
		fromVault: make([]bool, len(req.Inputs)),
		result:    make(chan guiResult, 1),
	}
	if !req.Expires.IsZero() {
		dur := req.Expires.Sub(s.now())
		if dur <= 0 {
			s.watchMu.Unlock()
			return nil, true, ErrExpired
		}
		p.timer = time.AfterFunc(dur, func() { s.expirePending(p) })
	}
	s.pending[id] = p
	ev := s.pendingEventLocked(p)
	removed, fallback := s.emitLocked(ev)
	s.watchMu.Unlock()
	s.finishDetached(removed, fallback)
	return p, true, nil
}

func (s *Server) waitPending(ctx context.Context, p *guiPending, req LocalRequest) (LocalDecision, error) {
	select {
	case res := <-p.result:
		if res.fallback {
			return s.approveWithZenity(ctx, req)
		}
		return res.dec, res.err
	case <-ctx.Done():
		s.cancelPending(p)
		return LocalDecision{}, ctx.Err()
	}
}

func (s *Server) cancelPending(p *guiPending) {
	s.watchMu.Lock()
	if s.pending[p.id] != p {
		s.watchMu.Unlock()
		return
	}
	delete(s.pending, p.id)
	if p.timer != nil {
		p.timer.Stop()
	}
	removed, fallback := s.emitLocked(Event{Event: "resolved", ID: p.id, Outcome: "cancelled"})
	s.watchMu.Unlock()
	s.finishDetached(removed, fallback)
}

func (s *Server) expirePending(p *guiPending) {
	s.watchMu.Lock()
	if s.pending[p.id] != p {
		s.watchMu.Unlock()
		return
	}
	delete(s.pending, p.id)
	if p.timer != nil {
		p.timer.Stop()
	}
	select {
	case p.result <- guiResult{err: ErrExpired}:
	default:
	}
	removed, fallback := s.emitLocked(Event{Event: "resolved", ID: p.id, Outcome: "expired"})
	s.watchMu.Unlock()
	s.finishDetached(removed, fallback)
}

// resolveLocked removes p and queues its result and the resolved event.
func (s *Server) resolveLocked(p *guiPending, res guiResult, outcome string) (removed []*watchConn, fallback []*guiPending) {
	if s.pending[p.id] != p {
		return nil, nil
	}
	delete(s.pending, p.id)
	if p.timer != nil {
		p.timer.Stop()
	}
	select {
	case p.result <- res:
	default:
	}
	return s.emitLocked(Event{Event: "resolved", ID: p.id, Outcome: outcome})
}

func (s *Server) guiDecide(id string, approved bool, values []string) rpcResponse {
	defer func() {
		for i := range values {
			values[i] = ""
		}
	}()
	s.watchMu.Lock()
	p := s.pending[id]
	if p == nil {
		s.watchMu.Unlock()
		return errorResponse("not_found")
	}
	if !approved {
		removed, fallback := s.resolveLocked(p, guiResult{dec: LocalDecision{Approved: false}}, "denied")
		s.watchMu.Unlock()
		s.finishDetached(removed, fallback)
		return rpcResponse{OK: true}
	}
	if !s.vault.IsOpen() {
		s.watchMu.Unlock()
		return errorResponse("unavailable")
	}
	out, err := s.fillValuesLocked(p, values)
	if err != nil {
		s.watchMu.Unlock()
		return failResponse(err)
	}
	if !s.vault.IsOpen() {
		s.watchMu.Unlock()
		return errorResponse("unavailable")
	}
	removed, fallback := s.resolveLocked(p, guiResult{
		dec: LocalDecision{Approved: true, Values: out},
	}, "approved")
	s.watchMu.Unlock()
	s.finishDetached(removed, fallback)
	return rpcResponse{OK: true}
}

// fillValuesLocked validates gui_decide values against p. For inputs that are
// in the vault (or were announced as fromVault), it re-reads the vault and
// never trusts a value sent by the app.
func (s *Server) fillValuesLocked(p *guiPending, values []string) ([]string, error) {
	if len(values) != len(p.req.Inputs) {
		return nil, ErrInvalid
	}
	entries, err := s.vault.entries()
	if err != nil {
		if errors.Is(err, ErrUnavailable) {
			return nil, ErrUnavailable
		}
		return nil, err
	}
	byName := make(map[string]vaultEntryJSON, len(entries))
	for _, e := range entries {
		byName[e.Name] = e
	}
	out := make([]string, len(p.req.Inputs))
	for i, in := range p.req.Inputs {
		var entry vaultEntryJSON
		hasEntry := false
		if in.Saved != "" {
			if e, ok := byName[in.Saved]; ok && typeCompatible(e.Type, in.Type) {
				entry = e
				hasEntry = true
			}
		}
		announced := i < len(p.fromVault) && p.fromVault[i]
		if hasEntry && (values[i] == "" || announced) {
			out[i] = entry.Value
			continue
		}
		if announced {
			return nil, ErrNotFound
		}
		if values[i] == "" || !utf8.ValidString(values[i]) {
			return nil, ErrInvalid
		}
		out[i] = values[i]
	}
	return out, nil
}

func writeEvent(conn net.Conn, ev Event) error {
	raw, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, err = conn.Write(raw)
	return err
}

func resetTimer(t *time.Timer, d time.Duration) {
	if !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
	t.Reset(d)
}

func (s *Server) watchWriter(w *watchConn) {
	ping := s.watchPing
	if ping <= 0 {
		ping = defaultWatchPing
	}
	timer := time.NewTimer(ping)
	defer timer.Stop()
	for {
		select {
		case <-w.done:
			return
		case ev := <-w.events:
			if err := writeEvent(w.conn, ev); err != nil {
				w.stop()
				return
			}
			resetTimer(timer, ping)
		case <-timer.C:
			if err := writeEvent(w.conn, Event{Event: "ping"}); err != nil {
				w.stop()
				return
			}
			timer.Reset(ping)
		}
	}
}

// serveWatch handles one watch request after the first line was decoded.
func (s *Server) serveWatch(ctx context.Context, conn *net.UnixConn, lines <-chan connLine) {
	w := s.addWatch(conn)
	if w == nil {
		_ = writeResponse(conn, errorResponse("too_many"))
		return
	}
	if err := writeResponse(conn, rpcResponse{OK: true}); err != nil {
		s.onWatchDisconnect(w)
		return
	}
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		s.watchWriter(w)
	}()
	select {
	case <-ctx.Done():
	case <-w.done:
	case <-lines:
		// Anything written after the watch request closes the connection.
	}
	s.onWatchDisconnect(w)
	<-writerDone
}
