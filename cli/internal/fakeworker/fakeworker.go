// Package fakeworker is an in-memory httptest Worker implementing the v1 API
// for CLI tests. It is test-only support code, never used by the binary.
package fakeworker

import (
	"bytes"
	"crypto/hmac"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"sort"
	"strconv"
	"sync"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

type requestRecord struct {
	env       protocol.Envelope
	response  *protocol.Response
	responded bool
}

type mailbox struct {
	pcTokenHash      string
	pairTokenHash    string
	phoneTokenHash   string
	pairingExpiresAt int64
	offer            *protocol.PairOffer
	reveal           *protocol.PairReveal
	confirmed        bool
	requests         map[string]*requestRecord
	order            []string
	notify           chan struct{}
	sync             map[string][]protocol.SyncMessage // by sender
}

// Fake is an in-memory Worker exposed over httptest.
type Fake struct {
	mu        sync.Mutex
	server    *httptest.Server
	mux       *http.ServeMux
	mailboxes map[string]*mailbox
	offset    time.Duration
	hook      func(http.ResponseWriter, *http.Request) bool
	counts    map[string]int
}

// New starts a fake Worker.
func New() *Fake {
	f := &Fake{
		mailboxes: make(map[string]*mailbox),
		counts:    make(map[string]int),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/mailboxes", f.handleCreateMailbox)
	mux.HandleFunc("PUT /v1/mailboxes/{m}/pairing", f.handlePutPairing)
	mux.HandleFunc("GET /v1/mailboxes/{m}/pairing", f.handleGetPairing)
	mux.HandleFunc("PUT /v1/mailboxes/{m}/pairing/reveal", f.handlePutReveal)
	mux.HandleFunc("GET /v1/mailboxes/{m}/pairing/reveal", f.handleGetReveal)
	mux.HandleFunc("POST /v1/mailboxes/{m}/pairing/confirm", f.handleConfirmPairing)
	mux.HandleFunc("PUT /v1/mailboxes/{m}/push", f.handlePutPush)
	mux.HandleFunc("POST /v1/mailboxes/{m}/sync", f.handleSync)
	mux.HandleFunc("DELETE /v1/mailboxes/{m}", f.handleDeleteMailbox)
	mux.HandleFunc("POST /v1/mailboxes/{m}/requests", f.handleCreateRequest)
	mux.HandleFunc("GET /v1/mailboxes/{m}/requests", f.handleListRequests)
	mux.HandleFunc("PUT /v1/mailboxes/{m}/requests/{id}/response", f.handlePutResponse)
	mux.HandleFunc("GET /v1/mailboxes/{m}/requests/{id}/response", f.handleGetResponse)
	mux.HandleFunc("DELETE /v1/mailboxes/{m}/requests/{id}", f.handleDeleteRequest)
	f.mux = mux
	f.server = httptest.NewServer(http.HandlerFunc(f.serveHTTP))
	return f
}

// Close shuts down the httptest server.
func (f *Fake) Close() { f.server.Close() }

// URL returns the base URL of the fake Worker.
func (f *Fake) URL() string { return f.server.URL }

// SetHook installs a hook that can intercept requests before the normal
// handler. Returning true means the hook fully handled the request.
func (f *Fake) SetHook(h func(http.ResponseWriter, *http.Request) bool) {
	f.mu.Lock()
	f.hook = h
	f.mu.Unlock()
}

// Advance moves the fake Worker's clock forward.
func (f *Fake) Advance(d time.Duration) {
	f.mu.Lock()
	f.offset += d
	f.mu.Unlock()
}

// SetOffset sets the fake Worker's clock offset from real time.
func (f *Fake) SetOffset(d time.Duration) {
	f.mu.Lock()
	f.offset = d
	f.mu.Unlock()
}

func (f *Fake) nowLocked() time.Time { return time.Now().Add(f.offset) }

func (f *Fake) serveHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	hook := f.hook
	key := r.Method + " " + r.URL.Path
	f.counts[key]++
	f.mu.Unlock()
	if hook != nil && hook(w, r) {
		return
	}
	f.mux.ServeHTTP(w, r)
}

// Count returns how many requests matched method+" "+path reached the fake
// Worker (including hooked requests).
func (f *Fake) Count(method, path string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.counts[method+" "+path]
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}

func readJSON(w http.ResponseWriter, r *http.Request, dst any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, 64*1024)
	if err := json.NewDecoder(r.Body).Decode(dst); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request")
		return false
	}
	return true
}

func tokenFrom(r *http.Request) string {
	h := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if len(h) <= len(prefix) || h[:len(prefix)] != prefix {
		return ""
	}
	return h[len(prefix):]
}

func tokenMatches(token, hash string) bool {
	if token == "" || hash == "" {
		return false
	}
	return hmac.Equal([]byte(protocol.TokenHash(token)), []byte(hash))
}

func (f *Fake) notifyLocked(mb *mailbox) {
	close(mb.notify)
	mb.notify = make(chan struct{})
}

func (f *Fake) authLocked(w http.ResponseWriter, r *http.Request, id, kind string) (*mailbox, bool) {
	mb := f.mailboxes[id]
	if mb == nil {
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return nil, false
	}
	tok := tokenFrom(r)
	ok := false
	switch kind {
	case "pc":
		ok = tokenMatches(tok, mb.pcTokenHash)
	case "phone":
		ok = tokenMatches(tok, mb.phoneTokenHash)
	case "pair":
		ok = tokenMatches(tok, mb.pairTokenHash)
	case "any":
		ok = tokenMatches(tok, mb.pcTokenHash) || tokenMatches(tok, mb.phoneTokenHash) || tokenMatches(tok, mb.pairTokenHash)
	}
	if !ok {
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return nil, false
	}
	return mb, true
}

func (f *Fake) handleCreateMailbox(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Mailbox       string `json:"mailbox"`
		PCTokenHash   string `json:"pcTokenHash"`
		PairTokenHash string `json:"pairTokenHash"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	if body.Mailbox == "" || body.PCTokenHash == "" || body.PairTokenHash == "" {
		writeErr(w, http.StatusBadRequest, "bad_request")
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if _, exists := f.mailboxes[body.Mailbox]; exists {
		writeErr(w, http.StatusConflict, "exists")
		return
	}
	exp := f.nowLocked().Add(5 * time.Minute).Unix()
	f.mailboxes[body.Mailbox] = &mailbox{
		pcTokenHash:      body.PCTokenHash,
		pairTokenHash:    body.PairTokenHash,
		pairingExpiresAt: exp,
		requests:         make(map[string]*requestRecord),
		notify:           make(chan struct{}),
	}
	writeJSON(w, http.StatusCreated, map[string]int64{"pairingExpiresAt": exp})
}

func (f *Fake) handlePutPairing(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pair")
	if !ok {
		return
	}
	if f.nowLocked().Unix() >= mb.pairingExpiresAt {
		writeErr(w, http.StatusGone, "expired")
		return
	}
	if mb.offer != nil {
		writeErr(w, http.StatusConflict, "exists")
		return
	}
	var body struct {
		SPKI      string `json:"spki"`
		EphPub    string `json:"ephPub"`
		Name      string `json:"name"`
		MAC       string `json:"mac"`
		PushToken string `json:"pushToken"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	if body.SPKI == "" || body.EphPub == "" || body.MAC == "" {
		writeErr(w, http.StatusBadRequest, "bad_request")
		return
	}
	mb.offer = &protocol.PairOffer{SPKI: body.SPKI, EphPub: body.EphPub, Name: body.Name, MAC: body.MAC}
	f.notifyLocked(mb)
	w.WriteHeader(http.StatusNoContent)
}

func (f *Fake) handleGetPairing(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pc")
	if !ok {
		return
	}
	if f.nowLocked().Unix() >= mb.pairingExpiresAt {
		writeErr(w, http.StatusGone, "expired")
		return
	}
	if mb.offer == nil {
		writeErr(w, http.StatusNotFound, "not_found")
		return
	}
	writeJSON(w, http.StatusOK, mb.offer)
}

func (f *Fake) handlePutReveal(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pc")
	if !ok {
		return
	}
	if f.nowLocked().Unix() >= mb.pairingExpiresAt {
		writeErr(w, http.StatusGone, "expired")
		return
	}
	if mb.offer == nil || mb.reveal != nil {
		writeErr(w, http.StatusConflict, "no_offer_or_revealed")
		return
	}
	var body protocol.PairReveal
	if !readJSON(w, r, &body) {
		return
	}
	if body.SigPub == "" || body.EphPub == "" || body.Nonce == "" || body.Name == "" {
		writeErr(w, http.StatusBadRequest, "bad_request")
		return
	}
	mb.reveal = &body
	f.notifyLocked(mb)
	w.WriteHeader(http.StatusNoContent)
}

func (f *Fake) handleGetReveal(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pair")
	if !ok {
		return
	}
	if f.nowLocked().Unix() >= mb.pairingExpiresAt {
		writeErr(w, http.StatusGone, "expired")
		return
	}
	if mb.reveal == nil {
		writeErr(w, http.StatusNotFound, "not_found")
		return
	}
	writeJSON(w, http.StatusOK, mb.reveal)
}

func (f *Fake) handleConfirmPairing(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pc")
	if !ok {
		return
	}
	if f.nowLocked().Unix() >= mb.pairingExpiresAt {
		writeErr(w, http.StatusGone, "expired")
		return
	}
	if mb.reveal == nil || mb.confirmed {
		writeErr(w, http.StatusConflict, "not_revealed")
		return
	}
	var body struct {
		PhoneTokenHash string `json:"phoneTokenHash"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	if body.PhoneTokenHash == "" {
		writeErr(w, http.StatusBadRequest, "bad_request")
		return
	}
	mb.phoneTokenHash = body.PhoneTokenHash
	mb.confirmed = true
	mb.pairTokenHash = ""
	mb.offer = nil
	mb.reveal = nil
	f.notifyLocked(mb)
	w.WriteHeader(http.StatusNoContent)
}

func (f *Fake) handlePutPush(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	if _, ok := f.authLocked(w, r, id, "phone"); !ok {
		return
	}
	var body struct {
		PushToken string `json:"pushToken"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (f *Fake) handleSync(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	mb := f.mailboxes[r.PathValue("m")]
	tok := tokenFrom(r)
	var side, peer string
	switch {
	case mb != nil && tokenMatches(tok, mb.pcTokenHash):
		side, peer = protocol.SyncFromPC, protocol.SyncFromPhone
	case mb != nil && tokenMatches(tok, mb.phoneTokenHash):
		side, peer = protocol.SyncFromPhone, protocol.SyncFromPC
	default:
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	var body struct {
		Ack     int64                 `json:"ack"`
		Message *protocol.SyncMessage `json:"message"`
	}
	if !readJSON(w, r, &body) {
		return
	}
	if mb.sync == nil {
		mb.sync = make(map[string][]protocol.SyncMessage)
	}
	waiting := []protocol.SyncMessage{}
	for _, m := range mb.sync[peer] {
		if m.Seq > body.Ack {
			waiting = append(waiting, m)
		}
	}
	mb.sync[peer] = waiting
	if body.Message != nil {
		mine := mb.sync[side]
		if len(mine) > 0 && body.Message.Seq <= mine[len(mine)-1].Seq {
			writeErr(w, http.StatusConflict, "conflict")
			return
		}
		mb.sync[side] = append(mine, *body.Message)
	}
	// One at a time, so that clients must handle pages.
	writeJSON(w, http.StatusOK, map[string]any{"messages": waiting[:min(1, len(waiting))], "pushed": false})
}

// PhoneSync makes the same call as the phone: it leaves a message, confirms up
// to ack and returns the messages waiting for it.
func (f *Fake) PhoneSync(phoneToken, mailboxID string, ack int64, message *protocol.SyncMessage) ([]protocol.SyncMessage, int, error) {
	var out struct {
		Messages []protocol.SyncMessage `json:"messages"`
	}
	body := map[string]any{"ack": ack, "message": message}
	status, err := f.doRaw(http.MethodPost, "/v1/mailboxes/"+mailboxID+"/sync", phoneToken, body, &out)
	return out.Messages, status, err
}

func (f *Fake) handleDeleteMailbox(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "any")
	if !ok {
		return
	}
	close(mb.notify)
	delete(f.mailboxes, id)
	w.WriteHeader(http.StatusNoContent)
}

func (f *Fake) handleCreateRequest(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pc")
	if !ok {
		return
	}
	if !mb.confirmed {
		writeErr(w, http.StatusConflict, "not_confirmed")
		return
	}
	var env protocol.Envelope
	if !readJSON(w, r, &env) {
		return
	}
	if env.ID == "" || env.Nonce == "" || env.Box == "" || env.ExpiresAt <= 0 {
		writeErr(w, http.StatusBadRequest, "bad_request")
		return
	}
	if _, exists := mb.requests[env.ID]; exists {
		writeErr(w, http.StatusConflict, "exists")
		return
	}
	pending := 0
	now := f.nowLocked().Unix()
	for _, rec := range mb.requests {
		if !rec.responded && rec.env.ExpiresAt > now {
			pending++
		}
	}
	if pending >= 10 {
		writeErr(w, http.StatusConflict, "too_many")
		return
	}
	mb.requests[env.ID] = &requestRecord{env: env}
	mb.order = append(mb.order, env.ID)
	f.notifyLocked(mb)
	writeJSON(w, http.StatusCreated, map[string]bool{"pushed": false})
}

func (f *Fake) handleListRequests(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "phone")
	if !ok {
		return
	}
	now := f.nowLocked().Unix()
	out := make([]protocol.Envelope, 0)
	for _, rid := range mb.order {
		rec := mb.requests[rid]
		if rec == nil || rec.responded || rec.env.ExpiresAt <= now {
			continue
		}
		out = append(out, rec.env)
	}
	writeJSON(w, http.StatusOK, map[string][]protocol.Envelope{"requests": out})
}

func (f *Fake) handlePutResponse(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	rid := r.PathValue("id")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "phone")
	if !ok {
		return
	}
	rec := mb.requests[rid]
	if rec == nil {
		writeErr(w, http.StatusNotFound, "not_found")
		return
	}
	if f.nowLocked().Unix() >= rec.env.ExpiresAt {
		writeErr(w, http.StatusGone, "expired")
		return
	}
	if rec.responded {
		writeErr(w, http.StatusConflict, "already_responded")
		return
	}
	var res protocol.Response
	if !readJSON(w, r, &res) {
		return
	}
	rec.response = &res
	rec.responded = true
	f.notifyLocked(mb)
	w.WriteHeader(http.StatusNoContent)
}

func (f *Fake) handleGetResponse(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	rid := r.PathValue("id")
	wait := 0
	if raw := r.URL.Query().Get("wait"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil {
			wait = n
		}
	}
	if wait < 0 {
		wait = 0
	}
	if wait > 25 {
		wait = 25
	}
	deadline := time.Now().Add(time.Duration(wait) * time.Second)
	tok := tokenFrom(r)
	for {
		f.mu.Lock()
		mb := f.mailboxes[id]
		if mb == nil {
			f.mu.Unlock()
			writeErr(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		if !tokenMatches(tok, mb.pcTokenHash) {
			f.mu.Unlock()
			writeErr(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		rec := mb.requests[rid]
		if rec == nil {
			f.mu.Unlock()
			writeErr(w, http.StatusNotFound, "not_found")
			return
		}
		if rec.responded {
			res := *rec.response
			res.Sync = len(mb.sync[protocol.SyncFromPhone]) > 0
			f.mu.Unlock()
			writeJSON(w, http.StatusOK, res)
			return
		}
		if f.nowLocked().Unix() >= rec.env.ExpiresAt {
			f.mu.Unlock()
			writeErr(w, http.StatusGone, "expired")
			return
		}
		ch := mb.notify
		remaining := time.Until(deadline)
		f.mu.Unlock()
		if remaining <= 0 {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		timer := time.NewTimer(remaining)
		select {
		case <-ch:
			timer.Stop()
		case <-r.Context().Done():
			timer.Stop()
			return
		case <-timer.C:
			w.WriteHeader(http.StatusNoContent)
			return
		}
	}
}

func (f *Fake) handleDeleteRequest(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("m")
	rid := r.PathValue("id")
	f.mu.Lock()
	defer f.mu.Unlock()
	mb, ok := f.authLocked(w, r, id, "pc")
	if !ok {
		return
	}
	if _, exists := mb.requests[rid]; exists {
		delete(mb.requests, rid)
		f.notifyLocked(mb)
	}
	w.WriteHeader(http.StatusNoContent)
}

// SeedPaired installs an already-confirmed pairing directly in memory.
func (f *Fake) SeedPaired(mailboxID, pcToken, phoneToken, spki, name string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	exp := f.nowLocked().Add(5 * time.Minute).Unix()
	f.mailboxes[mailboxID] = &mailbox{
		pcTokenHash:      protocol.TokenHash(pcToken),
		phoneTokenHash:   protocol.TokenHash(phoneToken),
		pairingExpiresAt: exp,
		confirmed:        true,
		requests:         make(map[string]*requestRecord),
		notify:           make(chan struct{}),
	}
}

func (f *Fake) doRaw(method, path, token string, body any, out any) (int, error) {
	var rd io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		rd = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, f.URL()+path, rd)
	if err != nil {
		return 0, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if out != nil && resp.StatusCode == http.StatusOK {
		if err := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(out); err != nil {
			return resp.StatusCode, err
		}
		return resp.StatusCode, nil
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	return resp.StatusCode, nil
}

// PutOfferRaw sends the phone's pairing offer with the pair token.
func (f *Fake) PutOfferRaw(pairToken, mailboxID string, offer protocol.PairOffer) (int, error) {
	body := map[string]string{
		"spki": offer.SPKI, "ephPub": offer.EphPub, "name": offer.Name, "mac": offer.MAC, "pushToken": "",
	}
	return f.doRaw(http.MethodPut, "/v1/mailboxes/"+mailboxID+"/pairing", pairToken, body, nil)
}

// PutRevealRaw sends the PC's reveal with the PC token.
func (f *Fake) PutRevealRaw(pcToken, mailboxID string, reveal protocol.PairReveal) (int, error) {
	return f.doRaw(http.MethodPut, "/v1/mailboxes/"+mailboxID+"/pairing/reveal", pcToken, reveal, nil)
}

// GetReveal fetches the reveal as the phone using the pair token.
func (f *Fake) GetReveal(pairToken, mailboxID string) (protocol.PairReveal, int, error) {
	var out protocol.PairReveal
	status, err := f.doRaw(http.MethodGet, "/v1/mailboxes/"+mailboxID+"/pairing/reveal", pairToken, nil, &out)
	return out, status, err
}

// WaitForReveal polls until the PC publishes the reveal.
func (f *Fake) WaitForReveal(pairToken, mailboxID string, timeout time.Duration) (protocol.PairReveal, error) {
	deadline := time.Now().Add(timeout)
	for {
		reveal, status, err := f.GetReveal(pairToken, mailboxID)
		if err != nil {
			return protocol.PairReveal{}, err
		}
		if status == http.StatusOK {
			return reveal, nil
		}
		if status != http.StatusNotFound {
			return protocol.PairReveal{}, fmt.Errorf("GET reveal: HTTP %d", status)
		}
		if time.Now().After(deadline) {
			return protocol.PairReveal{}, errors.New("timeout esperando la revelación")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// PhoneRequests fetches pending requests as the phone.
func (f *Fake) PhoneRequests(phone protocol.SimulatedPhone, mailboxID string) ([]protocol.Envelope, error) {
	req, err := http.NewRequest(http.MethodGet, f.URL()+"/v1/mailboxes/"+mailboxID+"/requests", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+phone.Keys.PhoneToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET requests: HTTP %d", resp.StatusCode)
	}
	var out struct {
		Requests []protocol.Envelope `json:"requests"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&out); err != nil {
		return nil, err
	}
	if out.Requests == nil {
		out.Requests = []protocol.Envelope{}
	}
	return out.Requests, nil
}

// PhonePutResponse uploads a response as the phone.
func (f *Fake) PhonePutResponse(phone protocol.SimulatedPhone, mailboxID, id string, res protocol.Response) error {
	body, err := json.Marshal(res)
	if err != nil {
		return err
	}
	req, err := http.NewRequest(http.MethodPut, f.URL()+"/v1/mailboxes/"+mailboxID+"/requests/"+id+"/response", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+phone.Keys.PhoneToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	io.Copy(io.Discard, resp.Body)
	if resp.StatusCode != http.StatusNoContent {
		return fmt.Errorf("PUT response: HTTP %d", resp.StatusCode)
	}
	return nil
}

// MailboxIDs returns the current mailbox IDs.
func (f *Fake) MailboxIDs() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	ids := make([]string, 0, len(f.mailboxes))
	for id := range f.mailboxes {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

// MailboxExists reports whether a mailbox exists.
func (f *Fake) MailboxExists(id string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	_, ok := f.mailboxes[id]
	return ok
}

// RequestExists reports whether a request record exists in a mailbox.
func (f *Fake) RequestExists(mailboxID, id string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	mb := f.mailboxes[mailboxID]
	if mb == nil {
		return false
	}
	_, ok := mb.requests[id]
	return ok
}

// WaitForMailbox waits until a mailbox exists and returns its ID.
func (f *Fake) WaitForMailbox(timeout time.Duration) (string, error) {
	deadline := time.Now().Add(timeout)
	for {
		ids := f.MailboxIDs()
		if len(ids) > 0 {
			return ids[0], nil
		}
		if time.Now().After(deadline) {
			return "", errors.New("timeout esperando buzón")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// WaitForPendingRequest waits for a pending request envelope in mailboxID.
func (f *Fake) WaitForPendingRequest(mailboxID string, timeout time.Duration) (protocol.Envelope, error) {
	deadline := time.Now().Add(timeout)
	for {
		f.mu.Lock()
		mb := f.mailboxes[mailboxID]
		if mb != nil {
			now := f.nowLocked().Unix()
			for _, rid := range mb.order {
				rec := mb.requests[rid]
				if rec != nil && !rec.responded && rec.env.ExpiresAt > now {
					env := rec.env
					f.mu.Unlock()
					return env, nil
				}
			}
		}
		f.mu.Unlock()
		if time.Now().After(deadline) {
			return protocol.Envelope{}, errors.New("timeout esperando solicitud")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// WaitForRequestDeleted waits until the request is deleted from the mailbox.
func (f *Fake) WaitForRequestDeleted(mailboxID, id string, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for {
		if !f.RequestExists(mailboxID, id) {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// WaitForMailboxDeleted waits until the mailbox is deleted.
func (f *Fake) WaitForMailboxDeleted(id string, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for {
		if !f.MailboxExists(id) {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(5 * time.Millisecond)
	}
}
