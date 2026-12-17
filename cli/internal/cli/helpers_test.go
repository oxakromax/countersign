package cli

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/fakeworker"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

type mockTerminal struct {
	mu              sync.Mutex
	interactive     bool
	passwords       []string
	lines           []string
	lineErr         error
	lineStarted     chan struct{}
	lineRelease     chan struct{}
	passwordStarted chan struct{}
	passwordRelease chan struct{}
}

func (m *mockTerminal) Interactive() bool { return m.interactive }

func (m *mockTerminal) ReadPassword(ctx context.Context, _ string) ([]byte, error) {
	m.mu.Lock()
	if m.passwordStarted != nil {
		select {
		case m.passwordStarted <- struct{}{}:
		default:
		}
	}
	release := m.passwordRelease
	if release != nil {
		m.mu.Unlock()
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-release:
			return []byte("token-falso"), nil
		}
	}
	defer m.mu.Unlock()
	if len(m.passwords) == 0 {
		return nil, errors.New("sin contraseña preparada")
	}
	s := m.passwords[0]
	m.passwords = m.passwords[1:]
	return []byte(s), nil
}

func (m *mockTerminal) ReadLine(ctx context.Context, _ string) (string, error) {
	m.mu.Lock()
	if m.lineStarted != nil {
		select {
		case m.lineStarted <- struct{}{}:
		default:
		}
	}
	release := m.lineRelease
	if release != nil {
		m.mu.Unlock()
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-release:
			return "si", nil
		}
	}
	defer m.mu.Unlock()
	if m.lineErr != nil {
		return "", m.lineErr
	}
	if len(m.lines) == 0 {
		return "", io.EOF
	}
	s := m.lines[0]
	m.lines = m.lines[1:]
	return s, nil
}

type testFixture struct {
	fake     *fakeworker.Fake
	mailbox  string
	phone    protocol.SimulatedPhone
	phoneKey *ecdsa.PrivateKey
	pcPub    ed25519.PublicKey
	pcPriv   ed25519.PrivateKey
	pairSec  []byte
	seed     []byte
	pcToken  string
	cfg      config.Config
	home     string
}

const testEnrollToken = "token-inscripcion-falso"

func newFixture(t *testing.T) *testFixture {
	t.Helper()
	keyring.MockInit()
	home := t.TempDir()
	t.Setenv("HOME", home)
	fake := fakeworker.New(testEnrollToken)
	t.Cleanup(fake.Close)
	mailbox := protocol.NewID()
	pairSec := make([]byte, 32)
	if _, err := rand.Read(pairSec); err != nil {
		t.Fatal(err)
	}
	keys, err := protocol.DeriveKeys(pairSec, mailbox)
	if err != nil {
		t.Fatal(err)
	}
	pcPub, pcPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pcTokBytes := make([]byte, 32)
	if _, err := rand.Read(pcTokBytes); err != nil {
		t.Fatal(err)
	}
	pcToken := protocol.B64(pcTokBytes)
	phoneKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	spkiBytes, err := x509.MarshalPKIXPublicKey(&phoneKey.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	name := "POCO falso"
	mac := protocol.PairMAC(keys.Mac, mailbox, spkiBytes, name)
	fake.SeedPaired(mailbox, pcToken, keys.PhoneToken, protocol.B64(spkiBytes), name, protocol.B64(mac))
	cfg := config.Config{
		Version:   1,
		URL:       fake.URL(),
		Mailbox:   mailbox,
		PCPub:     protocol.B64(pcPub),
		PCName:    "pc-falso",
		PhoneName: name,
		PhoneSPKI: protocol.B64(spkiBytes),
	}
	if err := config.SaveSecrets(pairSec, pcPriv.Seed(), pcToken); err != nil {
		t.Fatal(err)
	}
	if err := config.SaveConfig(cfg); err != nil {
		t.Fatal(err)
	}
	return &testFixture{
		fake:     fake,
		mailbox:  mailbox,
		phone:    protocol.SimulatedPhone{Key: phoneKey, Keys: keys, Mailbox: mailbox},
		phoneKey: phoneKey,
		pcPub:    pcPub,
		pcPriv:   pcPriv,
		pairSec:  pairSec,
		seed:     pcPriv.Seed(),
		pcToken:  pcToken,
		cfg:      cfg,
		home:     home,
	}
}

func defaultTestDeps() *Deps {
	d := DefaultDeps()
	d.PollInterval = 2 * time.Millisecond
	d.PendingDelay = 2 * time.Millisecond
	d.RetryBase = time.Millisecond
	return d
}

type cliResult struct {
	code int
	out  string
	err  string
}

func runCLI(t *testing.T, args []string, term Terminal, deps *Deps) cliResult {
	t.Helper()
	out := &syncBuffer{}
	errb := &syncBuffer{}
	streams := Streams{In: strings.NewReader(""), Out: out, Err: errb, Terminal: term}
	code := Run(args, streams, deps)
	return cliResult{code: code, out: out.String(), err: errb.String()}
}

func startCLI(t *testing.T, args []string, term Terminal, deps *Deps) (<-chan cliResult, *syncBuffer, *syncBuffer) {
	t.Helper()
	out := &syncBuffer{}
	errb := &syncBuffer{}
	streams := Streams{In: strings.NewReader(""), Out: out, Err: errb, Terminal: term}
	ch := make(chan cliResult, 1)
	go func() {
		code := Run(args, streams, deps)
		ch <- cliResult{code: code, out: out.String(), err: errb.String()}
	}()
	return ch, out, errb
}

func awaitResult(t *testing.T, ch <-chan cliResult, timeout time.Duration) cliResult {
	t.Helper()
	select {
	case r := <-ch:
		return r
	case <-time.After(timeout):
		t.Fatal("timeout esperando a la CLI")
		return cliResult{}
	}
}

func openPending(t *testing.T, fx *testFixture, env protocol.Envelope) (protocol.Request, []byte) {
	t.Helper()
	req, hash, err := protocol.OpenRequest(fx.phone.Keys, fx.pcPub, fx.mailbox, env, time.Now())
	if err != nil {
		t.Fatalf("OpenRequest: %v", err)
	}
	return req, hash
}

func approvePending(t *testing.T, fx *testFixture, env protocol.Envelope, values []string) (protocol.Request, protocol.Response) {
	t.Helper()
	req, hash := openPending(t, fx, env)
	res, err := fx.phone.Approve(req, hash, values, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return req, res
}

func approveOne(t *testing.T, fx *testFixture, env protocol.Envelope, secret []byte) (protocol.Request, protocol.Response) {
	t.Helper()
	return approvePending(t, fx, env, []string{string(secret)})
}

func denyPending(t *testing.T, fx *testFixture, env protocol.Envelope) (protocol.Request, protocol.Response) {
	t.Helper()
	req, hash := openPending(t, fx, env)
	res, err := fx.phone.Deny(req, hash, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return req, res
}

func parsePairingURI(t *testing.T, uri string) pairPayload {
	t.Helper()
	const prefix = "vistobueno://pair?d="
	if !strings.HasPrefix(uri, prefix) {
		t.Fatalf("URI inesperada: %q", uri)
	}
	raw, err := protocol.UnB64(strings.TrimPrefix(uri, prefix))
	if err != nil {
		t.Fatalf("payload base64: %v", err)
	}
	var p pairPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		t.Fatalf("payload JSON: %v", err)
	}
	return p
}

func assertNoSecret(t *testing.T, where, haystack string, secret []byte) {
	t.Helper()
	if len(secret) > 0 && strings.Contains(haystack, string(secret)) {
		t.Fatalf("el secreto apareció en %s", where)
	}
}

func waitFile(t *testing.T, path string, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		if _, err := os.Stat(path); err == nil {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("timeout esperando archivo %s", path)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func writeFakeProc(t *testing.T, root string, pid, ppid int, comm string, argv []string) {
	t.Helper()
	dir := filepath.Join(root, strconv.Itoa(pid))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	stat := fmt.Sprintf("%d (%s) S %d 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n", pid, comm, ppid)
	if err := os.WriteFile(filepath.Join(dir, "stat"), []byte(stat), 0o644); err != nil {
		t.Fatal(err)
	}
	var raw []byte
	for _, a := range argv {
		raw = append(raw, []byte(a)...)
		raw = append(raw, 0)
	}
	if err := os.WriteFile(filepath.Join(dir, "cmdline"), raw, 0o644); err != nil {
		t.Fatal(err)
	}
}

func fakeProcWithAgent(t *testing.T, agent string) string {
	t.Helper()
	root := t.TempDir()
	writeFakeProc(t, root, os.Getpid(), 90, "vb", []string{"vb"})
	writeFakeProc(t, root, 90, 1, agent, []string{agent})
	writeFakeProc(t, root, 1, 0, "init", []string{"init"})
	return root
}

func assertFileContent(t *testing.T, path string, want []byte) {
	t.Helper()
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("contenido de %s: %q, quiero %q", path, got, want)
	}
}
