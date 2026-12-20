//go:build linux

package agent

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/zalando/go-keyring"
	"golang.org/x/sys/unix"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

type fakeSession struct {
	ch chan struct{}
}

func newFakeSession() *fakeSession {
	return &fakeSession{ch: make(chan struct{}, 4)}
}

func (f *fakeSession) Watch(ctx context.Context, onLock func()) error {
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-f.ch:
			onLock()
		}
	}
}

func testEnv(t *testing.T) (string, Options, *fakeSession) {
	t.Helper()
	base := t.TempDir()
	// The agent reads the pairing: never the real one of this user.
	t.Setenv("HOME", filepath.Join(base, "home"))
	t.Setenv("USERPROFILE", os.Getenv("HOME"))
	keyring.MockInit()
	t.Setenv("XDG_RUNTIME_DIR", base)
	t.Setenv("XDG_DATA_HOME", filepath.Join(base, "data"))
	sess := newFakeSession()
	opts := Options{
		RuntimeDir: filepath.Join(base, "countersign"),
		DataDir:    filepath.Join(base, "data", "countersign"),
		Session:    sess,
	}
	return base, opts, sess
}

func startServer(t *testing.T, opts Options) (context.Context, context.CancelFunc, <-chan error) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Serve(ctx, opts)
	}()
	deadline := time.Now().Add(3 * time.Second)
	for {
		dctx, dcancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
		c, err := Dial(dctx)
		dcancel()
		if err == nil && c != nil {
			break
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatalf("el agente no atendió a tiempo")
		}
		time.Sleep(10 * time.Millisecond)
	}
	return ctx, cancel, done
}

func waitFor(t *testing.T, cond func() bool, what string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		if cond() {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("tiempo agotado esperando %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestPeerUIDVerification(t *testing.T) {
	if err := checkPeerUID(1000, 1000); err != nil {
		t.Fatalf("mismo UID debió aceptarse")
	}
	if err := checkPeerUID(1001, 1000); err == nil {
		t.Fatalf("UID ajeno debió rechazarse")
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "peer.sock")
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	type accepted struct {
		conn *net.UnixConn
		err  error
	}
	ch := make(chan accepted, 1)
	go func() {
		c, err := l.AcceptUnix()
		ch <- accepted{conn: c, err: err}
	}()
	client, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	a := <-ch
	if a.err != nil {
		t.Fatal(a.err)
	}
	defer a.conn.Close()
	uid, err := peerUID(a.conn)
	if err != nil {
		t.Fatalf("peerUID falló: %v", err)
	}
	if err := checkPeerUID(uid, uint32(os.Getuid())); err != nil {
		t.Fatalf("SO_PEERCRED debió devolver el UID propio")
	}
}

func TestServerSocketPermissionsAndPaths(t *testing.T) {
	base, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	sock := filepath.Join(base, "countersign", "agente.sock")
	info, err := os.Stat(sock)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("permisos del socket inesperados: %o", info.Mode().Perm())
	}
	dinfo, err := os.Stat(filepath.Dir(sock))
	if err != nil {
		t.Fatal(err)
	}
	if dinfo.Mode().Perm() != 0o700 {
		t.Fatalf("permisos del directorio inesperados: %o", dinfo.Mode().Perm())
	}
	if ctx.Err() != nil {
		t.Fatalf("el servidor terminó antes de tiempo")
	}
}

func TestMissingXDGRuntimeDirFailsClearly(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", "")
	_, err := NewServer(Options{DataDir: t.TempDir()})
	if err == nil || !strings.Contains(err.Error(), "XDG_RUNTIME_DIR") {
		t.Fatalf("sin XDG_RUNTIME_DIR debió fallar con mensaje claro, got %v", err)
	}
}

func TestClientMemoryVaultAndSessionLock(t *testing.T) {
	_, opts, sess := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		if err := <-done; err != nil {
			t.Fatalf("Serve devolvió error al cerrar: %v", err)
		}
	}()
	client, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	// Bóveda: crear, desbloquear, agregar, listar, bloquear y PIN erróneo.
	if err := client.CreateVault(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	st, err := client.Status(ctx)
	if err != nil || st.VaultOpen {
		t.Fatalf("bóveda recién creada debió quedar cerrada")
	}
	if err := client.Unlock(ctx, "000000"); !errors.Is(err, ErrWrongPIN) {
		t.Fatalf("PIN erróneo debió fallar")
	}
	if err := client.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	if err := client.AddVaultEntry(ctx, "token-x", typeSecret, "vault-value"); err != nil {
		t.Fatal(err)
	}
	entries, err := client.ListVault(ctx)
	if err != nil || len(entries) != 1 || entries[0].Name != "token-x" || entries[0].Type != typeSecret {
		t.Fatalf("listado de bóveda inesperado")
	}
	if err := client.Lock(ctx); err != nil {
		t.Fatal(err)
	}
	st, err = client.Status(ctx)
	if err != nil || st.VaultOpen {
		t.Fatalf("lock debió cerrar la bóveda")
	}
	if err := client.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}

	// Memoria recordada por buzón.
	inA := []protocol.Input{{Name: "A", Type: typeSecret, Saved: "a"}}
	inB := []protocol.Input{{Name: "B", Type: typeText, Saved: "b"}}
	exp := time.Now().Add(time.Hour)
	if err := client.Remember(ctx, "mb1", inA, []string{"mem-a"}, exp); err != nil {
		t.Fatal(err)
	}
	if err := client.Remember(ctx, "mb2", inB, []string{"mem-b"}, exp); err != nil {
		t.Fatal(err)
	}
	st, err = client.Status(ctx)
	if err != nil || st.Remembered != 2 || len(st.Saved) != 2 || st.Saved[0] != "a" || st.Saved[1] != "b" {
		t.Fatalf("estado de memoria inesperado")
	}
	if vals, ok, err := client.Lookup(ctx, "mb1", inA); err != nil || !ok || len(vals) != 1 || vals[0] != "mem-a" {
		t.Fatalf("lookup mb1 debió encontrar el valor")
	}
	if _, ok, _ := client.Lookup(ctx, "mb1", []protocol.Input{
		{Name: "A", Type: typeSecret, Saved: "a"},
		{Name: "B", Type: typeSecret, Saved: "b"},
	}); ok {
		t.Fatalf("lookup entre buzones no debe ser parcial ni exitoso")
	}
	if _, ok, _ := client.Lookup(ctx, "mb2", inA); ok {
		t.Fatalf("secret no debe llenar text")
	}
	if vals, ok, _ := client.Lookup(ctx, "mb2", []protocol.Input{{Name: "X", Type: typeSecret, Saved: "b"}}); !ok || len(vals) != 1 || vals[0] != "mem-b" {
		t.Fatalf("text sí debe llenar secret")
	}
	if err := client.Forget(ctx, "mb1"); err != nil {
		t.Fatal(err)
	}
	if _, ok, _ := client.Lookup(ctx, "mb1", inA); ok {
		t.Fatalf("Forget por buzón debió borrar mb1")
	}
	if _, ok, _ := client.Lookup(ctx, "mb2", inB); !ok {
		t.Fatalf("Forget por buzón no debió borrar mb2")
	}

	// Señal de bloqueo de sesión inyectada.
	sess.ch <- struct{}{}
	waitFor(t, func() bool {
		st, err := client.Status(ctx)
		return err == nil && !st.VaultOpen && st.Remembered == 0
	}, "bloqueo de sesión")
	if _, ok, _ := client.Lookup(ctx, "mb2", inB); ok {
		t.Fatalf("el bloqueo de sesión debió borrar la memoria")
	}
	if _, err := client.ListVault(ctx); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("el bloqueo de sesión debió cerrar la bóveda")
	}
}

func TestSingleInstanceAndStaleSocket(t *testing.T) {
	base, opts, _ := testEnv(t)
	_, cancel, done := startServer(t, opts)
	if err := Serve(context.Background(), opts); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("segundo agente debió devolver ErrAlreadyRunning, got %v", err)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("primer agente cerró con error: %v", err)
	}
	if _, err := os.Stat(filepath.Join(base, "countersign", "agente.sock")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("el socket debió eliminarse al cerrar")
	}

	base2, opts2, _ := testEnv(t)
	sock2 := filepath.Join(base2, "countersign", "agente.sock")
	if err := os.MkdirAll(filepath.Dir(sock2), 0o700); err != nil {
		t.Fatal(err)
	}
	fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Bind(fd, &unix.SockaddrUnix{Name: sock2}); err != nil {
		unix.Close(fd)
		t.Fatal(err)
	}
	unix.Close(fd)
	ctx2, cancel2, done2 := startServer(t, opts2)
	cancel2()
	if err := <-done2; err != nil {
		t.Fatalf("agente con socket viejo cerró con error: %v", err)
	}
	if ctx2.Err() == nil {
		t.Fatalf("contexto debió cancelarse")
	}
}

func TestDialWithoutAgent(t *testing.T) {
	base := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", base)
	if _, err := Dial(context.Background()); !errors.Is(err, ErrNotRunning) {
		t.Fatalf("Dial sin agente debió devolver ErrNotRunning, got %v", err)
	}
}
