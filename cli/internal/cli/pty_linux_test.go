//go:build linux

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/fakeworker"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"golang.org/x/sys/unix"
)

func openPTY(t *testing.T) (master, slave *os.File) {
	t.Helper()
	m, err := os.OpenFile("/dev/ptmx", os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.IoctlSetPointerInt(int(m.Fd()), unix.TIOCSPTLCK, 0); err != nil {
		_ = m.Close()
		t.Fatal(err)
	}
	n, err := unix.IoctlGetInt(int(m.Fd()), unix.TIOCGPTN)
	if err != nil {
		_ = m.Close()
		t.Fatal(err)
	}
	s, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		_ = m.Close()
		t.Fatal(err)
	}
	return m, s
}

func ptyEnv(home string, args []string) []string {
	argsJSON, _ := json.Marshal(args)
	env := make([]string, 0, len(os.Environ())+4)
	for _, kv := range os.Environ() {
		key := kv
		if i := strings.IndexByte(kv, '='); i >= 0 {
			key = kv[:i]
		}
		if key == "HOME" || strings.HasPrefix(key, "CSIGN_TEST_") || key == "CSIGN_ENROLL_TOKEN" || isSessionVar(key) {
			continue
		}
		env = append(env, kv)
	}
	env = append(env, isolatedSessionEnv(home)...)
	return append(env,
		"HOME="+home,
		"CSIGN_TEST_HELPER=1",
		"CSIGN_TEST_ARGS="+string(argsJSON),
	)
}

func startHelperPTY(t *testing.T, fx *testFixture, args []string) (*exec.Cmd, *os.File, *os.File) {
	t.Helper()
	master, slave := openPTY(t)
	exe, err := os.Executable()
	if err != nil {
		_ = master.Close()
		_ = slave.Close()
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestCLIHelper$")
	kr := helperKeyring{
		Root:    protocol.B64(fx.root),
		Seed:    protocol.B64(fx.seed),
		PCToken: fx.pcToken,
	}
	cmd.Env = helperEnv(fx.home, kr, args)
	cmd.Stdin = slave
	cmd.Stdout = slave
	cmd.Stderr = slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err := cmd.Start(); err != nil {
		_ = master.Close()
		_ = slave.Close()
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			_ = cmd.Process.Kill()
		}
		_ = master.Close()
		_ = slave.Close()
	})
	return cmd, master, slave
}

func TestPTYChildReadsDevTTY(t *testing.T) {
	fx := newFixture(t)
	witness := filepath.Join(t.TempDir(), "witness")
	script := `read x </dev/tty; printf '%s' "$x" > "$1"`
	args := []string{"pedir", "--motivo", "tty", "--env", "TOKEN", "--", "sh", "-c", script, "sh", witness}
	cmd, master, _ := startHelperPTY(t, fx, args)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	secret := []byte("secreto-falso-123")
	_, res := approveOne(t, fx, env, secret)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	time.Sleep(50 * time.Millisecond)
	if _, err := master.Write([]byte("respuesta-pty\n")); err != nil {
		t.Fatal(err)
	}
	code, err := waitHelper(t, cmd, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if code != 0 {
		t.Fatalf("código %d, quiero 0", code)
	}
	assertFileContent(t, witness, []byte("respuesta-pty"))
}

func TestPTYCtrlCReachesChildOnce(t *testing.T) {
	fx := newFixture(t)
	dir := t.TempDir()
	countFile := filepath.Join(dir, "count")
	pidFile := filepath.Join(dir, "pid")
	script := `trap 'echo INT >> "$1"' INT; trap 'exit 0' TERM; echo $$ > "$2"; while :; do sleep 0.05; done`
	args := []string{"pedir", "--motivo", "ctrl-c pty", "--env", "TOKEN", "--", "sh", "-c", script, "sh", countFile, pidFile}
	cmd, master, _ := startHelperPTY(t, fx, args)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	waitFile(t, pidFile, 5*time.Second)
	if _, err := master.Write([]byte{0x03}); err != nil {
		t.Fatal(err)
	}
	waitFile(t, countFile, 5*time.Second)
	time.Sleep(250 * time.Millisecond)
	raw, err := os.ReadFile(countFile)
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Count(string(raw), "INT"); got != 1 {
		t.Fatalf("el hijo recibió SIGINT %d veces (archivo %q)", got, raw)
	}
	if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	code, err := waitHelper(t, cmd, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if code != 0 {
		t.Fatalf("código %d, quiero 0", code)
	}
}

func TestPTYCloseTerminalKillsChild(t *testing.T) {
	fx := newFixture(t)
	pidFile := filepath.Join(t.TempDir(), "pid")
	script := `echo $$ > "$1"; exec sleep 30`
	args := []string{"pedir", "--motivo", "cerrar terminal", "--env", "TOKEN", "--", "sh", "-c", script, "sh", pidFile}
	cmd, master, slave := startHelperPTY(t, fx, args)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approveOne(t, fx, env, []byte("secreto-falso-123"))
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	waitFile(t, pidFile, 5*time.Second)
	rawPid, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	childPid, err := strconv.Atoi(strings.TrimSpace(string(rawPid)))
	if err != nil || childPid <= 0 {
		t.Fatalf("pid inválido: %q", rawPid)
	}
	_ = master.Close()
	_ = slave.Close()
	code, err := waitHelper(t, cmd, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if code != 128+int(syscall.SIGHUP) {
		t.Fatalf("código %d, quiero %d", code, 128+int(syscall.SIGHUP))
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		err := syscall.Kill(childPid, 0)
		if errors.Is(err, syscall.ESRCH) {
			break
		}
		if time.Now().After(deadline) {
			_ = syscall.Kill(childPid, syscall.SIGKILL)
			t.Fatalf("el hijo %d sigue vivo tras cerrar la terminal", childPid)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestHiddenTokenCtrlCRestoresEcho(t *testing.T) {
	home := t.TempDir()
	fake := fakeworker.New(testEnrollToken)
	defer fake.Close()
	master, slave := openPTY(t)
	defer master.Close()
	defer slave.Close()

	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestCLIHelper$")
	cmd.Env = ptyEnv(home, []string{"emparejar", "--url", fake.URL()})
	cmd.Stdin = slave
	cmd.Stdout = slave
	cmd.Stderr = slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
	})

	var mu sync.Mutex
	var out bytes.Buffer
	promptCh := make(chan struct{})
	go func() {
		buf := make([]byte, 1024)
		for {
			n, err := master.Read(buf)
			if n > 0 {
				mu.Lock()
				out.Write(buf[:n])
				seen := strings.Contains(out.String(), "Token de inscripción:")
				mu.Unlock()
				if seen {
					select {
					case promptCh <- struct{}{}:
					default:
					}
				}
			}
			if err != nil {
				return
			}
		}
	}()

	select {
	case <-promptCh:
	case <-time.After(5 * time.Second):
		t.Fatalf("no apareció el pedido de token; salida=%q", func() string {
			mu.Lock()
			defer mu.Unlock()
			return out.String()
		}())
	}

	// Esperar a que la lectura oculta haya desactivado el eco.
	deadline := time.Now().Add(2 * time.Second)
	for {
		st, err := unix.IoctlGetTermios(int(slave.Fd()), unix.TCGETS)
		if err == nil && st.Lflag&unix.ECHO == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("la lectura oculta no desactivó el eco")
		}
		time.Sleep(5 * time.Millisecond)
	}

	// Ctrl+C por la terminal (ISIG envía SIGINT al grupo en primer plano).
	if _, err := master.Write([]byte{0x03}); err != nil {
		t.Fatal(err)
	}
	code, err := waitHelper(t, cmd, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if code != 128+int(syscall.SIGINT) {
		t.Fatalf("código %d, quiero %d", code, 128+int(syscall.SIGINT))
	}
	st, err := unix.IoctlGetTermios(int(slave.Fd()), unix.TCGETS)
	if err != nil {
		t.Fatal(err)
	}
	if st.Lflag&unix.ECHO == 0 {
		t.Fatal("el eco de la terminal quedó desactivado tras Ctrl+C")
	}
	if ids := fake.MailboxIDs(); len(ids) != 0 {
		t.Fatalf("creó un buzón tras Ctrl+C en el token: %v", ids)
	}
}

func TestPairingQRClearedOnTerminal(t *testing.T) {
	for _, mode := range []string{"exito", "fallo", "interrupcion"} {
		t.Run(mode, func(t *testing.T) {
			fake, deps, term, qrCh := pairingSetup(t)
			t.Setenv("CSIGN_ENROLL_TOKEN", testEnrollToken)
			master, slave := openPTY(t)
			defer master.Close()
			defer slave.Close()

			var mu sync.Mutex
			var out bytes.Buffer
			readDone := make(chan struct{})
			go func() {
				defer close(readDone)
				buf := make([]byte, 4096)
				for {
					n, err := master.Read(buf)
					if n > 0 {
						mu.Lock()
						out.Write(buf[:n])
						mu.Unlock()
					}
					if err != nil {
						return
					}
				}
			}()
			codeCh := make(chan string, 1)
			if mode == "exito" {
				codeLineTerminal(term, codeCh)
			}
			if mode == "fallo" {
				fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
					if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/pairing") {
						w.WriteHeader(http.StatusOK)
						_, _ = w.Write([]byte("no-es-json"))
						return true
					}
					return false
				})
			}
			streams := Streams{In: strings.NewReader(""), Out: slave, Err: &syncBuffer{}, Terminal: term}
			resultCh := make(chan cliResult, 1)
			go func() {
				code := Run([]string{"emparejar", "--url", fake.URL()}, streams, deps)
				resultCh <- cliResult{code: code}
			}()
			uri := awaitQR(t, qrCh)
			switch mode {
			case "exito":
				p := parsePairingURI(t, uri)
				sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
				phoneOffer(t, fake, sp, pairToken, p.M)
				paired := phoneFinish(t, fake, sp, pairToken, p.M)
				codeCh <- paired.SAS
			case "interrupcion":
				if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
					t.Fatal(err)
				}
			}
			res := awaitResult(t, resultCh, 5*time.Second)
			wantCode := ExitOK
			if mode == "fallo" {
				wantCode = ExitVerification
			} else if mode == "interrupcion" {
				wantCode = 128 + int(syscall.SIGINT)
			}
			if res.code != wantCode {
				t.Fatalf("código %d, quiero %d", res.code, wantCode)
			}
			deadline := time.Now().Add(2 * time.Second)
			for {
				mu.Lock()
				s := out.String()
				mu.Unlock()
				if strings.Contains(s, "\x1b[?1049l") {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("no salió de la pantalla alternativa: %q", s)
				}
				time.Sleep(5 * time.Millisecond)
			}
			_ = master.Close()
			_ = slave.Close()
			<-readDone
			mu.Lock()
			s := out.String()
			mu.Unlock()
			enter := strings.Index(s, "\x1b[?1049h")
			leave := strings.Index(s, "\x1b[?1049l")
			if enter < 0 || leave < 0 || leave < enter {
				t.Fatalf("secuencias de limpieza del QR incorrectas: %q", s)
			}
		})
	}
}

func TestRealTerminalReadLineCancel(t *testing.T) {
	master, slave := openPTY(t)
	defer master.Close()
	defer slave.Close()
	term := newRealTerminal(slave, slave)
	ctx, cancel := context.WithCancel(context.Background())
	resCh := make(chan error, 1)
	go func() {
		_, err := term.ReadLine(ctx, "Confirma: ")
		resCh <- err
	}()
	time.Sleep(20 * time.Millisecond)
	cancel()
	select {
	case err := <-resCh:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("error %v, quiero context.Canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("ReadLine bloqueó tras cancelar el contexto")
	}
}
