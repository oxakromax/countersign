//go:build linux

package agent

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func waitWatchEvent(t *testing.T, ch <-chan Event, what string, match func(Event) bool) Event {
	t.Helper()
	deadline := time.NewTimer(3 * time.Second)
	defer deadline.Stop()
	for {
		select {
		case ev, ok := <-ch:
			if !ok {
				t.Fatalf("canal de eventos cerrado esperando %s", what)
			}
			if match == nil || match(ev) {
				return ev
			}
		case <-deadline.C:
			t.Fatalf("tiempo agotado esperando %s", what)
		}
	}
}

func openWatch(t *testing.T, ctx context.Context, c *Client) (<-chan Event, context.CancelFunc) {
	t.Helper()
	wctx, cancel := context.WithCancel(ctx)
	events, err := c.Watch(wctx)
	if err != nil {
		cancel()
		t.Fatalf("Watch falló: %v", err)
	}
	return events, cancel
}

type fakeRawWatch struct {
	conn net.Conn
	r    *bufio.Reader
}

func dialRawWatch(t *testing.T, opts Options) *fakeRawWatch {
	t.Helper()
	conn, err := net.Dial("unix", filepath.Join(opts.RuntimeDir, "agente.sock"))
	if err != nil {
		t.Fatalf("no se pudo conectar al socket: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	rw := &fakeRawWatch{conn: conn, r: bufio.NewReader(conn)}
	_ = conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
	if _, err := conn.Write([]byte(`{"op":"watch"}` + "\n")); err != nil {
		t.Fatalf("no se pudo escribir watch: %v", err)
	}
	line := rw.readLine(t)
	var resp rpcResponse
	if err := json.Unmarshal([]byte(line), &resp); err != nil || !resp.OK {
		t.Fatalf("respuesta inicial de watch inesperada: %q (%v)", line, err)
	}
	return rw
}

func (rw *fakeRawWatch) readLine(t *testing.T) string {
	t.Helper()
	_ = rw.conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	line, err := rw.r.ReadString('\n')
	if err != nil {
		t.Fatalf("no se pudo leer línea del watch: %v", err)
	}
	return strings.TrimRight(line, "\r\n")
}

func TestWatchStatusPendingAndGUIDecide(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	marker := filepath.Join(dir, "zenity-ran")
	t.Setenv("FAKE_ZENITY_TOUCH", marker)
	writeFakeScript(t, script, "touch \"$FAKE_ZENITY_TOUCH\"\nexit 0\n")
	_, opts, _ := testEnv(t)
	opts.Zenity = script
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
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
	if err := c.AddVaultEntry(ctx, "token-npm", typeSecret, "vault-secret-val"); err != nil {
		t.Fatal(err)
	}

	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	initial := waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	if initial.Status == nil || !initial.Status.VaultOpen || initial.Status.Remembered != 0 ||
		initial.Status.Saved == nil || len(initial.Status.Saved) != 0 {
		t.Fatalf("status inicial inesperado: %+v", initial.Status)
	}

	expires := time.Now().Add(2 * time.Minute)
	req := LocalRequest{
		Mailbox:   "mb",
		Reason:    "publicar paquete",
		Requester: "claude",
		Command:   []string{"/usr/bin/npm", "publish"},
		Cwd:       "/tmp/proyecto",
		Inputs: []protocol.Input{
			{Name: "A", Label: "Token npm", Type: typeSecret, Saved: "token-npm"},
			{Name: "B", Label: "Otro", Type: typeText},
		},
		Expires: expires,
	}
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, req)
		resCh <- localResult{dec: dec, err: err}
	}()

	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	p := pev.Pending
	if p == nil {
		t.Fatalf("evento pending sin datos")
	}
	rawID, err := base64.RawURLEncoding.DecodeString(p.ID)
	if err != nil || len(rawID) != 16 {
		t.Fatalf("id pendiente no es 16 bytes b64url sin relleno: %q", p.ID)
	}
	if p.Reason != req.Reason || p.Requester != req.Requester || p.Cwd != req.Cwd ||
		strings.Join(p.Command, " ") != "/usr/bin/npm publish" {
		t.Fatalf("pending inesperado: %+v", p)
	}
	if _, err := time.Parse(time.RFC3339, p.Expires); err != nil {
		t.Fatalf("expires no es RFC3339: %q", p.Expires)
	}
	if len(p.Inputs) != 2 || !p.Inputs[0].FromVault || p.Inputs[1].FromVault ||
		p.Inputs[0].Saved != "token-npm" || p.Inputs[0].Name != "A" {
		t.Fatalf("inputs pendientes inesperados: %+v", p.Inputs)
	}

	// Una segunda conexión watch recibe el status y el pending ya en curso.
	events2, stopWatch2 := openWatch(t, ctx, c)
	defer stopWatch2()
	st2 := waitWatchEvent(t, events2, "status de segunda conexión", func(ev Event) bool {
		return ev.Event == "status"
	})
	if st2.Status == nil || !st2.Status.VaultOpen {
		t.Fatalf("status de segunda conexión inesperado: %+v", st2.Status)
	}
	p2 := waitWatchEvent(t, events2, "pending de segunda conexión", func(ev Event) bool {
		return ev.Event == "pending"
	})
	if p2.Pending == nil || p2.Pending.ID != p.ID {
		t.Fatalf("segunda conexión no recibió el mismo pending")
	}

	if err := c.GUIDecide(ctx, p.ID, true, []string{"", "escrito"}); err != nil {
		t.Fatalf("GUIDecide aprobar falló: %v", err)
	}
	select {
	case res := <-resCh:
		if res.err != nil {
			t.Fatalf("ApproveLocal falló: %v", res.err)
		}
		if !res.dec.Approved || len(res.dec.Values) != 2 ||
			res.dec.Values[0] != "vault-secret-val" || res.dec.Values[1] != "escrito" {
			t.Fatalf("decisión inesperada: %+v", res.dec)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió tras gui_decide")
	}
	for _, ch := range []<-chan Event{events, events2} {
		rev := waitWatchEvent(t, ch, "resolved approved", func(ev Event) bool {
			return ev.Event == "resolved" && ev.ID == p.ID
		})
		if rev.Outcome != "approved" {
			t.Fatalf("outcome inesperado: %q", rev.Outcome)
		}
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no debió ejecutarse zenity con la app mirando")
	}
}

func TestGUIDecideClosedVaultThenUnlock(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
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
	if err := c.AddVaultEntry(ctx, "token-npm", typeSecret, "vault-secret-val"); err != nil {
		t.Fatal(err)
	}
	if err := c.Lock(ctx); err != nil {
		t.Fatal(err)
	}

	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	st := waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	if st.Status == nil || st.Status.VaultOpen {
		t.Fatalf("la bóveda debió empezar cerrada")
	}

	req := LocalRequest{
		Mailbox: "mb", Reason: "motivo", Requester: "claude",
		Inputs:  []protocol.Input{{Name: "A", Label: "Token", Type: typeSecret, Saved: "token-npm"}},
		Expires: time.Now().Add(2 * time.Minute),
	}
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, req)
		resCh <- localResult{dec: dec, err: err}
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	if pev.Pending == nil || len(pev.Pending.Inputs) != 1 || pev.Pending.Inputs[0].FromVault {
		t.Fatalf("con la bóveda cerrada fromVault debió ser false: %+v", pev.Pending)
	}

	if err := c.GUIDecide(ctx, pev.Pending.ID, true, []string{""}); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("aprobar con bóveda cerrada debió dar unavailable, got %v", err)
	}
	// La solicitud sigue esperando: no debe haber resolved.
	select {
	case ev := <-events:
		t.Fatalf("evento inesperado tras unavailable: %+v", ev)
	case <-time.After(120 * time.Millisecond):
	}

	if err := c.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status bóveda abierta", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && ev.Status.VaultOpen
	})
	if err := c.GUIDecide(ctx, pev.Pending.ID, true, []string{""}); err != nil {
		t.Fatalf("GUIDecide tras abrir la bóveda falló: %v", err)
	}
	select {
	case res := <-resCh:
		if res.err != nil || !res.dec.Approved || len(res.dec.Values) != 1 ||
			res.dec.Values[0] != "vault-secret-val" {
			t.Fatalf("decisión inesperada: dec=%+v err=%v", res.dec, res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió")
	}
	rev := waitWatchEvent(t, events, "resolved", func(ev Event) bool {
		return ev.Event == "resolved" && ev.ID == pev.Pending.ID
	})
	if rev.Outcome != "approved" {
		t.Fatalf("outcome inesperado: %q", rev.Outcome)
	}
}

func TestGUIDecideRejectWithoutVault(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	req := LocalRequest{
		Mailbox: "mb", Reason: "motivo", Requester: "claude",
		Expires: time.Now().Add(2 * time.Minute),
	}
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, req)
		resCh <- localResult{dec: dec, err: err}
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	if err := c.GUIDecide(ctx, pev.Pending.ID, false, nil); err != nil {
		t.Fatalf("rechazar sin bóveda no debió fallar: %v", err)
	}
	select {
	case res := <-resCh:
		if res.err != nil || res.dec.Approved {
			t.Fatalf("rechazo inesperado: dec=%+v err=%v", res.dec, res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió al rechazar")
	}
	rev := waitWatchEvent(t, events, "resolved denied", func(ev Event) bool {
		return ev.Event == "resolved" && ev.ID == pev.Pending.ID
	})
	if rev.Outcome != "denied" {
		t.Fatalf("outcome inesperado: %q", rev.Outcome)
	}
	if err := c.GUIDecide(ctx, pev.Pending.ID, false, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("id ya resuelto debió dar not_found, got %v", err)
	}
	if err := c.GUIDecide(ctx, "no-existe", false, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("id desconocido debió dar not_found, got %v", err)
	}
}

func TestWatchContextCancelEmitsCancelled(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	localCtx, cancelLocal := context.WithCancel(ctx)
	defer cancelLocal()
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(localCtx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Expires: time.Now().Add(2 * time.Minute),
		})
		resCh <- localResult{dec: dec, err: err}
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	cancelLocal()
	select {
	case res := <-resCh:
		if !errors.Is(res.err, context.Canceled) {
			t.Fatalf("cancelar el contexto debió devolver context.Canceled, got %v", res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió al cancelar")
	}
	rev := waitWatchEvent(t, events, "resolved cancelled", func(ev Event) bool {
		return ev.Event == "resolved" && ev.ID == pev.Pending.ID
	})
	if rev.Outcome != "cancelled" {
		t.Fatalf("outcome inesperado: %q", rev.Outcome)
	}
	if err := c.GUIDecide(ctx, pev.Pending.ID, false, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("la solicitud cancelada debió quedar resuelta, got %v", err)
	}
}

func TestWatchExpiryEmitsExpired(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Expires: time.Now().Add(120 * time.Millisecond),
		})
		resCh <- localResult{dec: dec, err: err}
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	rev := waitWatchEvent(t, events, "resolved expired", func(ev Event) bool {
		return ev.Event == "resolved" && ev.ID == pev.Pending.ID
	})
	if rev.Outcome != "expired" {
		t.Fatalf("outcome inesperado: %q", rev.Outcome)
	}
	select {
	case res := <-resCh:
		if !errors.Is(res.err, ErrExpired) {
			t.Fatalf("vencer debió devolver ErrExpired, got %v", res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió al vencer")
	}
}

func TestGUIDecideInvalidAndVaultMissing(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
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
	if err := c.AddVaultEntry(ctx, "token-npm", typeSecret, "vault-secret-val"); err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	req := LocalRequest{
		Mailbox: "mb", Reason: "motivo", Requester: "claude",
		Inputs: []protocol.Input{
			{Name: "A", Label: "Token", Type: typeSecret, Saved: "token-npm"},
			{Name: "B", Label: "Usuario", Type: typeText},
		},
		Expires: time.Now().Add(2 * time.Minute),
	}
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, req)
		resCh <- localResult{dec: dec, err: err}
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	id := pev.Pending.ID
	if err := c.GUIDecide(ctx, id, true, []string{""}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("largo incorrecto debió dar invalid, got %v", err)
	}
	if err := c.GUIDecide(ctx, id, true, []string{"", ""}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("valor vacío no-bóveda debió dar invalid, got %v", err)
	}
	if err := c.GUIDecide(ctx, id, true, []string{"", "x", "y"}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("largo extra debió dar invalid, got %v", err)
	}
	if err := c.RemoveVaultEntries(ctx, []string{"token-npm"}); err != nil {
		t.Fatal(err)
	}
	// Al quitarla, la solicitud se reenvía sin fromVault: la app debe pedir
	// el valor, y un valor vacío ya no se completa desde la bóveda.
	waitWatchEvent(t, events, "pending reenviado sin bóveda", func(ev Event) bool {
		return ev.Event == "pending" && ev.Pending != nil && ev.Pending.ID == id &&
			!ev.Pending.Inputs[0].FromVault
	})
	if err := c.GUIDecide(ctx, id, true, []string{"", "x"}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("entrada de bóveda faltante debió dar invalid, got %v", err)
	}
	if err := c.AddVaultEntry(ctx, "token-npm", typeSecret, "nuevo-valor"); err != nil {
		t.Fatal(err)
	}
	if err := c.GUIDecide(ctx, id, true, []string{"", "x"}); err != nil {
		t.Fatalf("GUIDecide debió aprobar tras restaurar la bóveda: %v", err)
	}
	select {
	case res := <-resCh:
		if res.err != nil || !res.dec.Approved || len(res.dec.Values) != 2 ||
			res.dec.Values[0] != "nuevo-valor" || res.dec.Values[1] != "x" {
			t.Fatalf("decisión inesperada: dec=%+v err=%v", res.dec, res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió")
	}
}

func TestNoWatchUsesZenity(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	marker := filepath.Join(dir, "zenity-ran")
	t.Setenv("FAKE_ZENITY_TOUCH", marker)
	writeFakeScript(t, script, "touch \"$FAKE_ZENITY_TOUCH\"\nexit 0\n")
	s := newApproveServer(t, script)
	prepareOpenVault(t, s)
	dec, err := s.ApproveLocal(context.Background(), LocalRequest{
		Reason: "motivo", Requester: "claude",
	})
	if err != nil || !dec.Approved {
		t.Fatalf("sin watch debió usar zenity: dec=%+v err=%v", dec, err)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("zenity falso debió ejecutarse: %v", err)
	}
}

func TestWatchDisconnectFallbackToZenityWhenVaultOpen(t *testing.T) {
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
  *) exit 1 ;;
esac
`)
	_, opts, _ := testEnv(t)
	opts.Zenity = script
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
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
	events, stopWatch := openWatch(t, ctx, c)
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && ev.Status.VaultOpen
	})
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Expires: time.Now().Add(2 * time.Minute),
		})
		resCh <- localResult{dec: dec, err: err}
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	stopWatch()
	select {
	case res := <-resCh:
		if res.err != nil || !res.dec.Approved {
			t.Fatalf("al desconectarse la app debió pasar a zenity: dec=%+v err=%v", res.dec, res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no pasó a zenity")
	}
	rawLog, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(rawLog), "--question") {
		t.Fatalf("zenity no recibió --question")
	}
	if err := c.GUIDecide(ctx, pev.Pending.ID, false, nil); !errors.Is(err, ErrNotFound) {
		t.Fatalf("la solicitud en zenity debió quedar fuera de la app, got %v", err)
	}
}

func TestWatchDisconnectClosedVaultReturnsUnavailable(t *testing.T) {
	dir := t.TempDir()
	script := filepath.Join(dir, "zenity")
	marker := filepath.Join(dir, "zenity-ran")
	t.Setenv("FAKE_ZENITY_TOUCH", marker)
	writeFakeScript(t, script, "touch \"$FAKE_ZENITY_TOUCH\"\nexit 0\n")
	_, opts, _ := testEnv(t)
	opts.Zenity = script
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Expires: time.Now().Add(2 * time.Minute),
		})
		resCh <- localResult{dec: dec, err: err}
	}()
	waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	stopWatch()
	select {
	case res := <-resCh:
		if !errors.Is(res.err, ErrUnavailable) {
			t.Fatalf("con bóveda cerrada la desconexión debió dar ErrUnavailable, got %v", res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió al desconectarse la app")
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no debió ejecutarse zenity con la bóveda cerrada")
	}
}

func TestWatchMaxConnections(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var cancels []context.CancelFunc
	for i := 0; i < maxWatches; i++ {
		events, stop := openWatch(t, ctx, c)
		cancels = append(cancels, stop)
		waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
			return ev.Event == "status"
		})
	}
	defer func() {
		for _, stop := range cancels {
			stop()
		}
	}()
	if _, err := c.Watch(ctx); !errors.Is(err, ErrTooMany) {
		t.Fatalf("quinta conexión watch debió dar ErrTooMany, got %v", err)
	}

	// Al cerrar una, se libera el cupo.
	cancels[0]()
	deadline := time.Now().Add(3 * time.Second)
	for {
		wctx, wcancel := context.WithCancel(ctx)
		events, err := c.Watch(wctx)
		if err == nil {
			cancels = append(cancels, wcancel)
			waitWatchEvent(t, events, "status de conexión reemplazo", func(ev Event) bool {
				return ev.Event == "status"
			})
			break
		}
		wcancel()
		if !errors.Is(err, ErrTooMany) {
			t.Fatalf("error inesperado al reabrir watch: %v", err)
		}
		if time.Now().After(deadline) {
			t.Fatalf("no se liberó el cupo de watch")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestWatchClientWriteClosesAndRemoves(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	rw := dialRawWatch(t, opts)
	// Consumir el status inicial.
	line := rw.readLine(t)
	if !strings.Contains(line, `"event":"status"`) {
		t.Fatalf("se esperaba status inicial, got %s", line)
	}
	_ = rw.conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
	if _, err := rw.conn.Write([]byte(`{"op":"ping"}` + "\n")); err != nil {
		t.Fatalf("no se pudo escribir en watch: %v", err)
	}
	_ = rw.conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := rw.r.ReadString('\n'); err == nil {
		t.Fatalf("escribir en una conexión watch debió cerrarla")
	}
	// El cupo queda libre: se pueden abrir 4 conexiones nuevas.
	var cancels []context.CancelFunc
	defer func() {
		for _, stop := range cancels {
			stop()
		}
	}()
	deadline := time.Now().Add(3 * time.Second)
	for i := 0; i < maxWatches; i++ {
		for {
			wctx, wcancel := context.WithCancel(ctx)
			events, err := c.Watch(wctx)
			if err != nil {
				wcancel()
				if !errors.Is(err, ErrTooMany) {
					t.Fatalf("error inesperado al reabrir watch: %v", err)
				}
				if time.Now().After(deadline) {
					t.Fatalf("el cupo de watch no se liberó tras cerrar la conexión")
				}
				time.Sleep(10 * time.Millisecond)
				continue
			}
			waitWatchEvent(t, events, "status de watch reabierto", func(ev Event) bool {
				return ev.Event == "status"
			})
			cancels = append(cancels, wcancel)
			break
		}
	}
}

func TestWatchEventsNeverContainValues(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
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
	const vaultSecret = "valor-secreto-boveda"
	const writtenSecret = "valor-escrito-secreto"
	if err := c.AddVaultEntry(ctx, "token-npm", typeSecret, vaultSecret); err != nil {
		t.Fatal(err)
	}
	rw := dialRawWatch(t, opts)
	rawLines := []string{rw.readLine(t)} // status inicial
	if !strings.Contains(rawLines[0], `"event":"status"`) {
		t.Fatalf("se esperaba status inicial, got %s", rawLines[0])
	}
	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	go func() {
		dec, err := c.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Inputs: []protocol.Input{
				{Name: "A", Label: "Token", Type: typeSecret, Saved: "token-npm"},
				{Name: "B", Label: "Otro", Type: typeText},
			},
			Expires: time.Now().Add(2 * time.Minute),
		})
		resCh <- localResult{dec: dec, err: err}
	}()
	pendingLine := rw.readLine(t)
	rawLines = append(rawLines, pendingLine)
	var pev Event
	if err := json.Unmarshal([]byte(pendingLine), &pev); err != nil || pev.Event != "pending" || pev.Pending == nil {
		t.Fatalf("pending crudo inválido: %s (%v)", pendingLine, err)
	}
	if strings.Contains(pendingLine, `"values"`) || strings.Contains(pendingLine, vaultSecret) {
		t.Fatalf("el evento pending no debe incluir valores")
	}
	if err := c.GUIDecide(ctx, pev.Pending.ID, true, []string{"", writtenSecret}); err != nil {
		t.Fatalf("GUIDecide falló: %v", err)
	}
	for {
		line := rw.readLine(t)
		rawLines = append(rawLines, line)
		if strings.Contains(line, `"event":"resolved"`) {
			break
		}
	}
	select {
	case res := <-resCh:
		if res.err != nil || !res.dec.Approved || len(res.dec.Values) != 2 ||
			res.dec.Values[0] != vaultSecret || res.dec.Values[1] != writtenSecret {
			t.Fatalf("decisión inesperada: dec=%+v err=%v", res.dec, res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió")
	}
	all := strings.Join(rawLines, "\n")
	for _, secret := range []string{vaultSecret, writtenSecret} {
		if strings.Contains(all, secret) {
			t.Fatalf("un valor apareció en eventos watch: %s", all)
		}
	}
}

func TestWatchPing(t *testing.T) {
	_, opts, _ := testEnv(t)
	s, err := NewServer(opts)
	if err != nil {
		t.Fatal(err)
	}
	s.watchPing = 60 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- s.Serve(ctx) }()
	defer func() {
		cancel()
		<-done
	}()
	var c *Client
	deadline := time.Now().Add(3 * time.Second)
	for {
		dctx, dcancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
		c, err = Dial(dctx)
		dcancel()
		if err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("el agente no atendió a tiempo: %v", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	waitWatchEvent(t, events, "ping", func(ev Event) bool {
		return ev.Event == "ping"
	})
}

func TestWatchStatusChangesAndLocksKeepPending(t *testing.T) {
	_, opts, sess := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	c, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.CreateVault(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	st := waitWatchEvent(t, events, "status inicial", func(ev Event) bool {
		return ev.Event == "status"
	})
	if st.Status == nil || st.Status.VaultOpen {
		t.Fatalf("status inicial debió ser bóveda cerrada")
	}
	if err := c.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status abierta", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && ev.Status.VaultOpen
	})
	if err := c.AddVaultEntry(ctx, "token-x", typeSecret, "v"); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status tras vault_add", func(ev Event) bool {
		return ev.Event == "status"
	})
	inputs := []protocol.Input{{Name: "A", Type: typeSecret, Saved: "token-x"}}
	if err := c.Remember(ctx, "mb", inputs, []string{"v"}, time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status recordado", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil &&
			ev.Status.Remembered == 1 && len(ev.Status.Saved) == 1 && ev.Status.Saved[0] == "token-x"
	})
	if err := c.Forget(ctx, "mb"); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status olvidado", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil &&
			ev.Status.Remembered == 0 && ev.Status.Saved != nil && len(ev.Status.Saved) == 0
	})
	if err := c.Remember(ctx, "mb", inputs, []string{"v"}, time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status recordado de nuevo", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && ev.Status.Remembered == 1
	})

	type localResult struct {
		dec LocalDecision
		err error
	}
	resCh := make(chan localResult, 1)
	doneCh := make(chan struct{})
	go func() {
		dec, err := c.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Expires: time.Now().Add(2 * time.Minute),
		})
		resCh <- localResult{dec: dec, err: err}
		close(doneCh)
	}()
	pev := waitWatchEvent(t, events, "pending", func(ev Event) bool {
		return ev.Event == "pending"
	})
	id := pev.Pending.ID
	if err := c.Lock(ctx); err != nil {
		t.Fatal(err)
	}
	st = waitWatchEvent(t, events, "status bloqueo bóveda", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && !ev.Status.VaultOpen
	})
	if st.Status.Remembered != 1 {
		t.Fatalf("bloquear la bóveda no debe borrar la memoria: %+v", st.Status)
	}
	expectOnlyResentPending(t, events, doneCh, id, "bloquear la bóveda")
	if err := c.GUIDecide(ctx, id, true, nil); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("aprobar con bóveda bloqueada debió dar unavailable, got %v", err)
	}

	// Bloqueo de sesión: cierra bóveda y borra memoria, pero no cancela el pending.
	sess.ch <- struct{}{}
	waitWatchEvent(t, events, "status bloqueo sesión", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && !ev.Status.VaultOpen && ev.Status.Remembered == 0
	})
	expectOnlyResentPending(t, events, doneCh, id, "bloquear la sesión")

	if err := c.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	waitWatchEvent(t, events, "status abierta tras bloqueo", func(ev Event) bool {
		return ev.Event == "status" && ev.Status != nil && ev.Status.VaultOpen
	})
	if err := c.GUIDecide(ctx, id, true, nil); err != nil {
		t.Fatalf("GUIDecide tras desbloquear falló: %v", err)
	}
	select {
	case res := <-resCh:
		if res.err != nil || !res.dec.Approved {
			t.Fatalf("decisión inesperada: dec=%+v err=%v", res.dec, res.err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("ApproveLocal no volvió")
	}
	waitWatchEvent(t, events, "resolved approved", func(ev Event) bool {
		return ev.Event == "resolved" && ev.ID == id && ev.Outcome == "approved"
	})
}

// expectOnlyResentPending checks that, after a status change, the request is
// still waiting and the only extra events are the same request sent again.
func expectOnlyResentPending(t *testing.T, events <-chan Event, done <-chan struct{}, id, what string) {
	t.Helper()
	deadline := time.After(150 * time.Millisecond)
	for {
		select {
		case <-done:
			t.Fatalf("%s no debe cancelar la solicitud pendiente", what)
		case ev := <-events:
			if ev.Event == "pending" && ev.Pending != nil && ev.Pending.ID == id {
				continue
			}
			t.Fatalf("evento inesperado tras %s: %+v", what, ev)
		case <-deadline:
			return
		}
	}
}

func TestWatchResendsPendingWhenVaultOpens(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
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
	if err := c.AddVaultEntry(ctx, "token-x", typeSecret, "valor-boveda"); err != nil {
		t.Fatal(err)
	}
	if err := c.Lock(ctx); err != nil {
		t.Fatal(err)
	}
	events, stopWatch := openWatch(t, ctx, c)
	defer stopWatch()
	waitWatchEvent(t, events, "status inicial", func(ev Event) bool { return ev.Event == "status" })

	resCh := make(chan LocalDecision, 1)
	go func() {
		dec, _ := c.ApproveLocal(ctx, LocalRequest{
			Mailbox: "mb", Reason: "motivo", Requester: "claude",
			Inputs:  []protocol.Input{{Name: "A", Type: typeSecret, Saved: "token-x"}},
			Expires: time.Now().Add(2 * time.Minute),
		})
		resCh <- dec
	}()
	first := waitWatchEvent(t, events, "pending con bóveda cerrada", func(ev Event) bool {
		return ev.Event == "pending"
	})
	if first.Pending.Inputs[0].FromVault {
		t.Fatal("con la bóveda cerrada no puede venir de la bóveda")
	}
	if err := c.Unlock(ctx, "123456"); err != nil {
		t.Fatal(err)
	}
	again := waitWatchEvent(t, events, "pending reenviado", func(ev Event) bool {
		return ev.Event == "pending" && ev.Pending != nil && ev.Pending.ID == first.Pending.ID
	})
	if !again.Pending.Inputs[0].FromVault {
		t.Fatal("tras abrir la bóveda, la entrada debió marcarse fromVault")
	}
	if err := c.GUIDecide(ctx, first.Pending.ID, true, []string{""}); err != nil {
		t.Fatal(err)
	}
	select {
	case dec := <-resCh:
		if !dec.Approved || len(dec.Values) != 1 || dec.Values[0] != "valor-boveda" {
			t.Fatalf("decisión inesperada: aprobada=%v largo=%d", dec.Approved, len(dec.Values))
		}
	case <-time.After(3 * time.Second):
		t.Fatal("ApproveLocal no volvió")
	}
}
