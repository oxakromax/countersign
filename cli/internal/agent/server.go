package agent

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

const (
	maxMessageBytes = 1 << 20 // 1 MiB is plenty for a local line request
	callTimeout     = 30 * time.Second
)

type rpcRequest struct {
	Op        string           `json:"op"`
	Mailbox   string           `json:"mailbox,omitempty"`
	Inputs    []protocol.Input `json:"inputs,omitempty"`
	Values    []string         `json:"values,omitempty"`
	ExpiresAt int64            `json:"expiresAt,omitempty"` // Unix nanoseconds
	Pin       string           `json:"pin,omitempty"`
	Local     *LocalRequest    `json:"local,omitempty"`
	Name      string           `json:"name,omitempty"`
	Names     []string         `json:"names,omitempty"`
	Type      string           `json:"type,omitempty"`
	Value     string           `json:"value,omitempty"`
	ID        string           `json:"id,omitempty"`
	Approved  *bool            `json:"approved,omitempty"`
}

type rpcResponse struct {
	OK       bool           `json:"ok"`
	Error    string         `json:"error,omitempty"`
	Values   []string       `json:"values,omitempty"`
	Found    bool           `json:"found,omitempty"`
	Status   *Status        `json:"status,omitempty"`
	Decision *LocalDecision `json:"decision,omitempty"`
	Entries  []VaultEntry   `json:"entries,omitempty"`
	Catalog  *PhoneCatalog  `json:"catalog,omitempty"`
}

// Server holds the agent's memory, vault and local approval state. Use
// NewServer and Serve, or the package-level Serve function.
type Server struct {
	opts       Options
	now        func() time.Time
	zenity     string
	runtimeDir string
	dataDir    string
	sockPath   string
	vaultPath  string
	session    SessionWatcher

	mem   *memoryStore
	vault *vaultStore
	sync  *syncer

	approvalMu   sync.Mutex
	approvals    map[uint64]context.CancelFunc
	nextApproval uint64

	watchMu   sync.Mutex
	watchPing time.Duration
	watches   map[*watchConn]struct{}
	pending   map[string]*guiPending

	// pairMu is held during a pairing: there is at most one at a time.
	pairMu sync.Mutex

	connMu sync.Mutex
	conns  map[net.Conn]struct{}
	wg     sync.WaitGroup
	ctx    context.Context // ends with Serve; for work that outlives a connection
}

// NewServer resolves paths and creates the in-memory state without listening.
func NewServer(opts Options) (*Server, error) {
	now := opts.Now
	if now == nil {
		now = time.Now
	}
	runtimeDir, err := resolveRuntimeDir(opts)
	if err != nil {
		return nil, err
	}
	dataDir, err := resolveDataDir(opts)
	if err != nil {
		return nil, err
	}
	zenity := opts.Zenity
	if zenity == "" {
		zenity = "zenity"
	}
	session := opts.Session
	if session == nil {
		session = dbusSessionWatcher{}
	}
	s := &Server{
		opts:       opts,
		now:        now,
		zenity:     zenity,
		runtimeDir: runtimeDir,
		dataDir:    dataDir,
		sockPath:   filepath.Join(runtimeDir, "agente.sock"),
		vaultPath:  filepath.Join(dataDir, "boveda"),
		session:    session,
		mem:        newMemoryStore(now),
		vault:      newVaultStore(filepath.Join(dataDir, "boveda"), now),
		approvals:  make(map[uint64]context.CancelFunc),
		watchPing:  defaultWatchPing,
		watches:    make(map[*watchConn]struct{}),
		pending:    make(map[string]*guiPending),
		conns:      make(map[net.Conn]struct{}),
	}
	s.mem.onChange = s.emitStatus
	s.sync = newSyncer(s)
	return s, nil
}

// Serve runs the agent until ctx is canceled. A healthy existing agent makes
// it return ErrAlreadyRunning; a stale socket is replaced.
func Serve(ctx context.Context, opts Options) error {
	s, err := NewServer(opts)
	if err != nil {
		return err
	}
	return s.Serve(ctx)
}

// Serve starts listening on the private Unix socket and blocks until ctx is
// canceled.
func (s *Server) Serve(ctx context.Context) error {
	s.ctx = ctx
	l, err := s.listen()
	if err != nil {
		return err
	}
	watchCtx, watchCancel := context.WithCancel(ctx)
	watcherDone := make(chan struct{})
	go func() {
		defer close(watcherDone)
		_ = s.session.Watch(watchCtx, s.lockAll)
	}()

	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		s.sync.run(ctx)
	}()

	stop := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = l.Close()
			s.closeConns()
		case <-stop:
		}
	}()

	var acceptErr error
	for {
		conn, err := l.AcceptUnix()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				break
			}
			acceptErr = err
			break
		}
		s.wg.Add(1)
		uid, err := peerUID(conn)
		if err != nil || checkPeerUID(uid, uint32(os.Getuid())) != nil {
			s.wg.Done()
			_ = conn.Close()
			continue
		}
		s.trackConn(conn)
		go s.handleConn(ctx, conn)
	}

	close(stop)
	watchCancel()
	_ = l.Close()
	s.closeConns()
	s.wg.Wait()
	<-watcherDone
	_ = os.Remove(s.sockPath)
	return acceptErr
}

func (s *Server) listen() (*net.UnixListener, error) {
	if err := os.MkdirAll(s.runtimeDir, 0o700); err != nil {
		return nil, fmt.Errorf("no se pudo crear el directorio del agente: %w", err)
	}
	if err := os.Chmod(s.runtimeDir, 0o700); err != nil {
		return nil, fmt.Errorf("no se pudieron ajustar los permisos del directorio del agente: %w", err)
	}
	info, err := os.Lstat(s.sockPath)
	if err == nil {
		if info.IsDir() {
			return nil, errors.New("la ruta del socket del agente es un directorio")
		}
		if info.Mode()&os.ModeSocket != 0 && probeAgent(s.sockPath) {
			return nil, ErrAlreadyRunning
		}
		if err := os.Remove(s.sockPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("no se pudo reemplazar el socket viejo del agente: %w", err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("no se pudo comprobar el socket del agente: %w", err)
	}
	addr := &net.UnixAddr{Name: s.sockPath, Net: "unix"}
	l, err := net.ListenUnix("unix", addr)
	if err != nil {
		return nil, fmt.Errorf("no se pudo abrir el socket del agente: %w", err)
	}
	if err := os.Chmod(s.sockPath, 0o600); err != nil {
		_ = l.Close()
		return nil, fmt.Errorf("no se pudieron ajustar los permisos del socket: %w", err)
	}
	return l, nil
}

func probeAgent(path string) bool {
	conn, err := net.DialTimeout("unix", path, 500*time.Millisecond)
	if err != nil {
		return false
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(time.Second))
	if _, err := conn.Write([]byte(`{"op":"ping"}` + "\n")); err != nil {
		return false
	}
	line, err := bufio.NewReader(io.LimitReader(conn, 4096)).ReadBytes('\n')
	if err != nil && len(line) == 0 {
		return false
	}
	var resp rpcResponse
	if err := json.Unmarshal(bytes.TrimSpace(line), &resp); err != nil {
		return false
	}
	return resp.OK
}

func (s *Server) trackConn(conn net.Conn) {
	s.connMu.Lock()
	s.conns[conn] = struct{}{}
	s.connMu.Unlock()
}

func (s *Server) untrackConn(conn net.Conn) {
	s.connMu.Lock()
	delete(s.conns, conn)
	s.connMu.Unlock()
}

func (s *Server) closeConns() {
	s.connMu.Lock()
	list := make([]net.Conn, 0, len(s.conns))
	for c := range s.conns {
		list = append(list, c)
	}
	s.connMu.Unlock()
	for _, c := range list {
		_ = c.Close()
	}
}

func writeResponse(conn net.Conn, resp rpcResponse) error {
	raw, err := json.Marshal(resp)
	if err != nil {
		raw = []byte(`{"ok":false,"error":"internal"}`)
	}
	raw = append(raw, '\n')
	defer zeroBytes(raw)
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, err = conn.Write(raw)
	return err
}

func errorResponse(code string) rpcResponse {
	return rpcResponse{OK: false, Error: code}
}

func errorCode(err error) string {
	switch {
	case err == nil:
		return ""
	case errors.Is(err, ErrInvalidPIN):
		return "invalid_pin"
	case errors.Is(err, ErrInvalid):
		return "invalid"
	case errors.Is(err, ErrWrongPIN):
		return "wrong_pin"
	case errors.Is(err, ErrRateLimited):
		return "rate_limited"
	case errors.Is(err, ErrNoVault):
		return "no_vault"
	case errors.Is(err, ErrVaultExists):
		return "vault_exists"
	case errors.Is(err, ErrEntryExists):
		return "entry_exists"
	case errors.Is(err, ErrNotFound):
		return "not_found"
	case errors.Is(err, ErrExpired):
		return "expired"
	case errors.Is(err, ErrVaultPermissions):
		return "vault_permissions"
	case errors.Is(err, ErrCorruptVault):
		return "corrupt"
	case errors.Is(err, ErrUnavailable):
		return "unavailable"
	case errors.Is(err, ErrTooMany):
		return "too_many"
	default:
		return "internal"
	}
}

func failResponse(err error) rpcResponse {
	return errorResponse(errorCode(err))
}

type connLine struct {
	line []byte
	err  error
}

func (s *Server) handleConn(ctx context.Context, conn *net.UnixConn) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel() // also ends the reader below
	defer s.wg.Done()
	defer s.untrackConn(conn)
	defer conn.Close()

	lines := make(chan connLine, 8)
	go func() {
		defer close(lines)
		scanner := bufio.NewScanner(conn)
		scanner.Buffer(make([]byte, 64*1024), maxMessageBytes)
		for {
			if !scanner.Scan() {
				if err := scanner.Err(); err != nil && !errors.Is(err, io.EOF) {
					select {
					case lines <- connLine{err: err}:
					case <-ctx.Done():
					}
				}
				return
			}
			line := append([]byte(nil), scanner.Bytes()...)
			select {
			case lines <- connLine{line: line}:
			case <-ctx.Done():
				return
			}
		}
	}()

	var queued []connLine
	for {
		var msg connLine
		if len(queued) > 0 {
			msg = queued[0]
			queued = queued[1:]
		} else {
			select {
			case <-ctx.Done():
				return
			case m, ok := <-lines:
				if !ok {
					return
				}
				msg = m
			}
		}
		if msg.err != nil {
			_ = writeResponse(conn, errorResponse("too_large"))
			return
		}
		line := bytes.TrimSpace(msg.line)
		if len(line) == 0 {
			continue
		}
		var req rpcRequest
		err := json.Unmarshal(line, &req)
		zeroBytes(line)
		if err != nil {
			if err := writeResponse(conn, errorResponse("invalid")); err != nil {
				return
			}
			continue
		}
		if req.Op == "watch" {
			s.serveWatch(ctx, conn, lines)
			return
		}
		if req.Op == "pair" {
			s.servePair(ctx, conn, lines)
			return
		}
		reqCtx, cancel := context.WithCancel(ctx)
		done := make(chan rpcResponse, 1)
		go func() {
			done <- s.dispatch(reqCtx, req)
		}()
		var resp rpcResponse
		got := false
		for !got {
			select {
			case resp = <-done:
				got = true
			case <-ctx.Done():
				cancel()
				<-done
				return
			case m, ok := <-lines:
				if !ok {
					// The client closed the connection (for example because it
					// canceled its context): cancel the local window too.
					cancel()
					<-done
					return
				}
				queued = append(queued, m)
			}
		}
		cancel()
		if err := writeResponse(conn, resp); err != nil {
			return
		}
	}
}

func (s *Server) dispatch(ctx context.Context, req rpcRequest) rpcResponse {
	switch req.Op {
	case "ping":
		return rpcResponse{OK: true}
	case "lookup":
		values, found, err := s.mem.Lookup(req.Mailbox, req.Inputs)
		if err != nil {
			return failResponse(err)
		}
		resp := rpcResponse{OK: true, Found: found}
		if found {
			resp.Values = values
		}
		return resp
	case "remember":
		expires := time.Unix(0, req.ExpiresAt)
		if err := s.mem.Remember(req.Mailbox, req.Inputs, req.Values, expires); err != nil {
			return failResponse(err)
		}
		s.emitStatus()
		return rpcResponse{OK: true}
	case "forget":
		s.mem.Forget(req.Mailbox)
		s.emitStatus()
		return rpcResponse{OK: true}
	case "unlock":
		if err := s.vault.Unlock(req.Pin); err != nil {
			return failResponse(err)
		}
		s.emitStatus()
		s.sync.kick(syncNow)
		return rpcResponse{OK: true}
	case "lock":
		s.lockVault()
		return rpcResponse{OK: true}
	case "status":
		st := s.status()
		return rpcResponse{OK: true, Status: &st}
	case "approve_local":
		if req.Local == nil {
			return errorResponse("invalid")
		}
		dec, err := s.ApproveLocal(ctx, *req.Local)
		if err != nil {
			return failResponse(err)
		}
		return rpcResponse{OK: true, Decision: &dec}
	case "gui_decide":
		if req.Approved == nil {
			for i := range req.Values {
				req.Values[i] = ""
			}
			return errorResponse("invalid")
		}
		return s.guiDecide(req.ID, *req.Approved, req.Values)
	case "vault_create":
		if err := s.vault.Create(req.Pin); err != nil {
			return failResponse(err)
		}
		return rpcResponse{OK: true}
	case "vault_add":
		if err := s.vault.Add(req.Name, req.Type, req.Value); err != nil {
			return failResponse(err)
		}
		s.emitStatus()
		s.sync.kick(syncSoon)
		return rpcResponse{OK: true}
	case "vault_remove":
		names := req.Names
		if req.Name != "" {
			names = append(names, req.Name)
		}
		if err := s.vault.Remove(names...); err != nil {
			return failResponse(err)
		}
		s.emitStatus()
		s.sync.kick(syncSoon)
		return rpcResponse{OK: true}
	case "vault_send":
		if err := s.vault.Resend(req.Names); err != nil {
			return failResponse(err)
		}
		s.emitStatus()
		s.sync.kick(syncNow)
		return rpcResponse{OK: true}
	case "sync":
		if !s.vault.IsOpen() {
			return errorResponse("unavailable")
		}
		if req.Type == "auto" {
			s.sync.kick(syncIfStale)
		} else {
			s.sync.kick(syncNow)
		}
		return rpcResponse{OK: true}
	case "vault_list":
		entries, err := s.vault.List()
		if err != nil {
			return failResponse(err)
		}
		return rpcResponse{OK: true, Entries: entries}
	case "catalog":
		catalog, err := s.vault.Catalog()
		if err != nil {
			return failResponse(err)
		}
		return rpcResponse{OK: true, Catalog: &catalog}
	default:
		return errorResponse("invalid")
	}
}

func (s *Server) status() Status {
	count, names := s.mem.Snapshot()
	if names == nil {
		names = []string{}
	}
	paired, phone := pairedPhone()
	st := Status{VaultOpen: s.vault.IsOpen(), Remembered: count, Saved: names, Paired: paired, Phone: phone}
	if st.VaultOpen && paired {
		st.Sync = s.sync.status()
	}
	return st
}

func (s *Server) lockAll() {
	s.cancelApprovals()
	s.mem.Clear()
	s.vault.Lock()
	s.emitStatus()
}

func (s *Server) lockVault() {
	s.vault.Lock()
	s.cancelApprovals()
	s.emitStatus()
}

func (s *Server) registerApproval(parent context.Context) (context.Context, func(), error) {
	if !s.vault.IsOpen() {
		return nil, nil, ErrUnavailable
	}
	ctx, cancel := context.WithCancel(parent)
	s.approvalMu.Lock()
	s.nextApproval++
	id := s.nextApproval
	s.approvals[id] = cancel
	s.approvalMu.Unlock()
	cleanup := func() {
		s.approvalMu.Lock()
		delete(s.approvals, id)
		s.approvalMu.Unlock()
		cancel()
	}
	if !s.vault.IsOpen() {
		cleanup()
		return nil, nil, ErrUnavailable
	}
	return ctx, cleanup, nil
}

func (s *Server) cancelApprovals() {
	s.approvalMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(s.approvals))
	for _, cancel := range s.approvals {
		cancels = append(cancels, cancel)
	}
	s.approvalMu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
}
