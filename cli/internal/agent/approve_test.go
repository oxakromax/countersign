//go:build linux

package agent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func writeFakeScript(t *testing.T, path, body string) {
	t.Helper()
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
		t.Fatal(err)
	}
}

func newApproveServer(t *testing.T, script string) *Server {
	t.Helper()
	dir := t.TempDir()
	s, err := NewServer(Options{
		RuntimeDir: filepath.Join(dir, "run"),
		DataDir:    filepath.Join(dir, "data"),
		Zenity:     script,
	})
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func prepareOpenVault(t *testing.T, s *Server) {
	t.Helper()
	if err := s.vault.Create("123456"); err != nil {
		t.Fatal(err)
	}
	if err := s.vault.Unlock("123456"); err != nil {
		t.Fatal(err)
	}
	if err := s.vault.Add("token-npm", "secret", "vault-secret-val"); err != nil {
		t.Fatal(err)
	}
	if err := s.vault.Add("usuario", "text", "vault-text-val"); err != nil {
		t.Fatal(err)
	}
	if err := s.vault.Add("solo-secreta", "secret", "vault-hidden-val"); err != nil {
		t.Fatal(err)
	}
}

func splitInvocations(log string) [][]string {
	parts := strings.Split(log, "---ARGS---\n")
	var out [][]string
	for _, p := range parts {
		if p == "" {
			continue
		}
		out = append(out, strings.Split(strings.TrimRight(p, "\n"), "\n"))
	}
	return out
}

func findInvocation(invs [][]string, flag string) []string {
	for _, inv := range invs {
		for _, a := range inv {
			if a == flag {
				return inv
			}
		}
	}
	return nil
}

func TestApproveLocalClosedVaultShowsNothing(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	touch := filepath.Join(dir, "touch")
	t.Setenv("FAKE_ZENITY_TOUCH", touch)
	writeFakeScript(t, script, "touch \"$FAKE_ZENITY_TOUCH\"\nexit 0\n")
	s := newApproveServer(t, script)
	_, err := s.ApproveLocal(context.Background(), LocalRequest{
		Mailbox: "mb", Reason: "motivo", Requester: "claude",
		Command: []string{"echo", "hola"}, Cwd: "/tmp",
	})
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("bóveda cerrada debió devolver ErrUnavailable, got %v", err)
	}
	if _, statErr := os.Stat(touch); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("no debió ejecutarse zenity con la bóveda cerrada")
	}
}

func TestApproveLocalExpiredShowsNothing(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	touch := filepath.Join(dir, "touch")
	t.Setenv("FAKE_ZENITY_TOUCH", touch)
	writeFakeScript(t, script, "touch \"$FAKE_ZENITY_TOUCH\"\nexit 0\n")
	s := newApproveServer(t, script)
	prepareOpenVault(t, s)
	_, err := s.ApproveLocal(context.Background(), LocalRequest{
		Expires: time.Now().Add(-time.Second),
	})
	if !errors.Is(err, ErrExpired) {
		t.Fatalf("solicitud vencida debió devolver ErrExpired, got %v", err)
	}
	if _, statErr := os.Stat(touch); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("no debió ejecutarse zenity para una solicitud vencida")
	}
}

func TestApproveLocalFillsVaultAndPromptsRest(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	logPath := filepath.Join(dir, "log")
	t.Setenv("FAKE_ZENITY_LOG", logPath)
	writeFakeScript(t, script, `{
  printf '%s\n' '---ARGS---' >> "$FAKE_ZENITY_LOG"
  for a in "$@"; do printf '%s\n' "$a" >> "$FAKE_ZENITY_LOG"; done
}
case " $* " in
  *" --question "*) exit 0 ;;
  *" --password "*) printf '%s\n' 'pedida-secreta' ;;
  *" --entry "*) printf '%s\n' 'pedida-visible' ;;
  *) exit 1 ;;
esac
`)
	s := newApproveServer(t, script)
	prepareOpenVault(t, s)
	req := LocalRequest{
		Mailbox:   "mb",
		Reason:    "publicar paquete",
		Requester: "claude",
		Command:   []string{"/usr/bin/npm", "publish", "--access", "public"},
		Cwd:       "/home/persona/proyecto",
		Inputs: []protocol.Input{
			{Name: "A", Label: "Token npm", Type: typeSecret, Saved: "token-npm"},
			{Name: "B", Label: "Otro secreto", Type: typeSecret},
			{Name: "C", Label: "Usuario", Type: typeText, Saved: "usuario"},
			{Name: "D", Label: "Visible <x>&", Type: typeText, Saved: "solo-secreta"},
		},
		Expires: time.Now().Add(5 * time.Minute),
	}
	dec, err := s.ApproveLocal(context.Background(), req)
	if err != nil {
		t.Fatalf("ApproveLocal falló: %v", err)
	}
	if !dec.Approved || len(dec.Values) != 4 {
		t.Fatalf("decisión inesperada: approved=%v len=%d", dec.Approved, len(dec.Values))
	}
	want := []string{"vault-secret-val", "pedida-secreta", "vault-text-val", "pedida-visible"}
	for i := range want {
		if dec.Values[i] != want[i] {
			t.Fatalf("valor inesperado en índice %d", i)
		}
	}
	rawLog, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	log := string(rawLog)
	for _, wantText := range []string{
		"escrito por claude, sin verificar",
		"publicar paquete",
		"/usr/bin/npm\npublish\n--access\npublic",
		"/home/persona/proyecto",
		"Token npm",
		"--no-markup",
	} {
		if !strings.Contains(log, wantText) {
			t.Fatalf("la ventana no mostró %q", wantText)
		}
	}
	for _, secret := range []string{"vault-secret-val", "vault-text-val", "vault-hidden-val", "pedida-secreta", "pedida-visible"} {
		if strings.Contains(log, secret) {
			t.Fatalf("un valor apareció en los argumentos de zenity")
		}
	}
	invs := splitInvocations(log)
	if findInvocation(invs, "--password") == nil || findInvocation(invs, "--entry") == nil {
		t.Fatalf("faltaron las ventanas de pedir valores")
	}
	entry := findInvocation(invs, "--entry")
	escaped := false
	for _, a := range entry {
		if strings.Contains(a, "&lt;x&gt;&amp;") {
			escaped = true
		}
	}
	if !escaped {
		t.Fatalf("el texto de --entry no se escapó para zenity")
	}
}

func TestApproveLocalReject(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	logPath := filepath.Join(dir, "log")
	t.Setenv("FAKE_ZENITY_LOG", logPath)
	writeFakeScript(t, script, `{
  printf '%s\n' '---ARGS---' >> "$FAKE_ZENITY_LOG"
  for a in "$@"; do printf '%s\n' "$a" >> "$FAKE_ZENITY_LOG"; done
}
case " $* " in
  *" --question "*) exit 1 ;;
  *) exit 0 ;;
esac
`)
	s := newApproveServer(t, script)
	prepareOpenVault(t, s)
	req := LocalRequest{
		Mailbox: "mb", Reason: "motivo", Requester: "claude",
		Command: []string{"rm", "-rf", "/tmp/x"}, Cwd: "/tmp",
		Inputs: []protocol.Input{{Name: "A", Type: typeSecret}},
	}
	dec, err := s.ApproveLocal(context.Background(), req)
	if err != nil {
		t.Fatalf("rechazo no debe ser error: %v", err)
	}
	if dec.Approved || dec.Values != nil {
		t.Fatalf("decisión debió ser rechazo sin valores")
	}
	rawLog, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	log := string(rawLog)
	if strings.Contains(log, "--password") || strings.Contains(log, "--entry") {
		t.Fatalf("no debió pedir valores tras rechazar")
	}
}

func TestApproveLocalCancelKillsZenity(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	pidPath := filepath.Join(dir, "pid")
	t.Setenv("FAKE_ZENITY_PID", pidPath)
	writeFakeScript(t, script, "echo $$ > \"$FAKE_ZENITY_PID\"\nexec sleep 30\n")
	s := newApproveServer(t, script)
	prepareOpenVault(t, s)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	type result struct {
		dec LocalDecision
		err error
	}
	done := make(chan result, 1)
	go func() {
		dec, err := s.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Cwd: "/tmp",
		})
		done <- result{dec: dec, err: err}
	}()
	deadline := time.Now().Add(2 * time.Second)
	var rawPID []byte
	for {
		b, err := os.ReadFile(pidPath)
		if err == nil && len(strings.TrimSpace(string(b))) > 0 {
			rawPID = b
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("zenity falso no arrancó")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	select {
	case res := <-done:
		if !errors.Is(res.err, context.Canceled) {
			t.Fatalf("cancelar el ctx debió devolver context.Canceled, got %v", res.err)
		}
		if res.dec.Approved {
			t.Fatalf("no debió aprobarse al cancelar")
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió tras cancelar el ctx")
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(rawPID)))
	if err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(2 * time.Second)
	for {
		if err := syscall.Kill(pid, 0); errors.Is(err, syscall.ESRCH) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("el proceso zenity quedó vivo tras cancelar")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestApproveLocalSessionLockCancelsWindow(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	pidPath := filepath.Join(dir, "pid")
	t.Setenv("FAKE_ZENITY_PID", pidPath)
	writeFakeScript(t, script, "echo $$ > \"$FAKE_ZENITY_PID\"\nexec sleep 30\n")
	s := newApproveServer(t, script)
	prepareOpenVault(t, s)
	done := make(chan error, 1)
	go func() {
		_, err := s.ApproveLocal(context.Background(), LocalRequest{Reason: "x"})
		done <- err
	}()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if _, err := os.Stat(pidPath); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("zenity falso no arrancó")
		}
		time.Sleep(10 * time.Millisecond)
	}
	s.lockAll()
	select {
	case err := <-done:
		if !errors.Is(err, ErrUnavailable) {
			t.Fatalf("al bloquear la sesión debió devolver ErrUnavailable, got %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("la ventana no se cerró al bloquear la sesión")
	}
}

func TestClientApproveLocalCancelKillsWindow(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	pidPath := filepath.Join(dir, "pid")
	t.Setenv("FAKE_ZENITY_PID", pidPath)
	writeFakeScript(t, script, "echo $$ > \"$FAKE_ZENITY_PID\"\nexec sleep 30\n")
	_, opts, _ := testEnv(t)
	opts.Zenity = script
	ctx, cancelServer, doneServer := startServer(t, opts)
	defer func() {
		cancelServer()
		<-doneServer
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.CreateVault(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	if err := c.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	appCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := c.ApproveLocal(appCtx, LocalRequest{Reason: "x", Requester: "claude"})
		done <- err
	}()
	deadline := time.Now().Add(2 * time.Second)
	var rawPID []byte
	for {
		b, err := os.ReadFile(pidPath)
		if err == nil && len(strings.TrimSpace(string(b))) > 0 {
			rawPID = b
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("zenity falso no arrancó")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("cancelar el ctx del cliente debió devolver context.Canceled, got %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal del cliente no volvió al cancelar")
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(rawPID)))
	if err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(2 * time.Second)
	for {
		if err := syscall.Kill(pid, 0); errors.Is(err, syscall.ESRCH) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("el proceso zenity quedó vivo tras cancelar el cliente")
		}
		time.Sleep(10 * time.Millisecond)
	}
	st, err := c.Status(ctx)
	if err != nil || !st.VaultOpen {
		t.Fatalf("el agente debió seguir vivo y con la bóveda abierta")
	}
}
