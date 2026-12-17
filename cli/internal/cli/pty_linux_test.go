//go:build linux

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/fakeworker"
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
		if key == "HOME" || strings.HasPrefix(key, "VB_TEST_") || key == "VB_ENROLL_TOKEN" {
			continue
		}
		env = append(env, kv)
	}
	return append(env,
		"HOME="+home,
		"VB_TEST_HELPER=1",
		"VB_TEST_ARGS="+string(argsJSON),
	)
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
