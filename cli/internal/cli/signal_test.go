//go:build unix

package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

type helperKeyring struct {
	Root    string `json:"root"`
	Seed    string `json:"seed"`
	PCToken string `json:"pcToken"`
}

// TestCLIHelper is re-executed as a subprocess by signal tests. It uses a
// mocked keyring so the real PC keyring is never touched.
func TestCLIHelper(t *testing.T) {
	if os.Getenv("CSIGN_TEST_HELPER") != "1" {
		return
	}
	keyring.MockInit()
	if raw := os.Getenv("CSIGN_TEST_KEYRING"); raw != "" {
		var kr helperKeyring
		if err := json.Unmarshal([]byte(raw), &kr); err != nil {
			fmt.Fprintln(os.Stderr, "helper keyring json")
			os.Exit(99)
		}
		root, err1 := protocol.UnB64(kr.Root)
		seed, err2 := protocol.UnB64(kr.Seed)
		if err1 != nil || err2 != nil {
			fmt.Fprintln(os.Stderr, "helper keyring decode")
			os.Exit(99)
		}
		if err := config.SaveSecrets(root, seed, kr.PCToken); err != nil {
			fmt.Fprintln(os.Stderr, "helper keyring save")
			os.Exit(99)
		}
	}
	var args []string
	if err := json.Unmarshal([]byte(os.Getenv("CSIGN_TEST_ARGS")), &args); err != nil {
		fmt.Fprintln(os.Stderr, "helper args json")
		os.Exit(99)
	}
	code := Main(args)
	os.Exit(code)
}

func helperEnv(home string, kr helperKeyring, args []string) []string {
	krJSON, _ := json.Marshal(kr)
	argsJSON, _ := json.Marshal(args)
	env := make([]string, 0, len(os.Environ())+5)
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
	env = append(env,
		"HOME="+home,
		"CSIGN_TEST_HELPER=1",
		"CSIGN_TEST_KEYRING="+string(krJSON),
		"CSIGN_TEST_ARGS="+string(argsJSON),
	)
	return env
}

func startHelper(t *testing.T, fx *testFixture, args []string) (*exec.Cmd, *syncBuffer, *syncBuffer) {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestCLIHelper$")
	// Nueva sesión sin terminal de control: /dev/tty no está disponible.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	kr := helperKeyring{
		Root:    protocol.B64(fx.root),
		Seed:    protocol.B64(fx.seed),
		PCToken: fx.pcToken,
	}
	cmd.Env = helperEnv(fx.home, kr, args)
	out, errb := &syncBuffer{}, &syncBuffer{}
	cmd.Stdout = out
	cmd.Stderr = errb
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			_ = cmd.Process.Kill()
		}
	})
	return cmd, out, errb
}

func waitHelper(t *testing.T, cmd *exec.Cmd, timeout time.Duration) (int, error) {
	t.Helper()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		if err == nil {
			return 0, nil
		}
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			return ee.ExitCode(), nil
		}
		return -1, err
	case <-time.After(timeout):
		_ = cmd.Process.Kill()
		return -1, errors.New("timeout esperando al helper")
	}
}

func TestSignalWhileWaitingCancelsRequest(t *testing.T) {
	cases := []struct {
		name string
		sig  os.Signal
		want int
	}{
		{"SIGINT", os.Interrupt, 128 + int(syscall.SIGINT)},
		{"SIGTERM", syscall.SIGTERM, 128 + int(syscall.SIGTERM)},
		{"SIGHUP", syscall.SIGHUP, 128 + int(syscall.SIGHUP)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fx := newFixture(t)
			witness := filepath.Join(t.TempDir(), "witness")
			args := []string{"pedir", "--motivo", "esperar", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
			cmd, out, errb := startHelper(t, fx, args)
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 5*time.Second)
			if err != nil {
				t.Fatalf("helper no creó la solicitud: %v (out=%q err=%q)", err, out.String(), errb.String())
			}
			if err := cmd.Process.Signal(tc.sig); err != nil {
				t.Fatal(err)
			}
			code, err := waitHelper(t, cmd, 5*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			if code != tc.want {
				t.Fatalf("código %d, quiero %d (out=%q err=%q)", code, tc.want, out.String(), errb.String())
			}
			if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 3*time.Second) {
				t.Fatal("no canceló la solicitud en el Worker")
			}
			if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("el comando se ejecutó tras la señal")
			}
		})
	}
}

func TestNoTerminalSignalsReachChildOnce(t *testing.T) {
	cases := []struct {
		name   string
		sig    os.Signal
		marker string
	}{
		{"SIGINT", os.Interrupt, "INT"},
		{"SIGTERM", syscall.SIGTERM, "TERM"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fx := newFixture(t)
			dir := t.TempDir()
			countFile := filepath.Join(dir, "count")
			pidFile := filepath.Join(dir, "pid")
			script := `trap 'echo INT >> "$1"' INT; trap 'echo TERM >> "$1"' TERM; echo $$ > "$2"; while :; do sleep 0.05; done`
			args := []string{"pedir", "--motivo", "sin terminal", "--env", "TOKEN", "--", "sh", "-c", script, "sh", countFile, pidFile}
			cmd, out, errb := startHelper(t, fx, args)
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 5*time.Second)
			if err != nil {
				t.Fatalf("helper no creó la solicitud: %v (out=%q err=%q)", err, out.String(), errb.String())
			}
			secret := []byte("secreto-falso-123")
			_, res := approveOne(t, fx, env, secret)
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
			if err := cmd.Process.Signal(tc.sig); err != nil {
				t.Fatal(err)
			}
			waitFile(t, countFile, 5*time.Second)
			time.Sleep(250 * time.Millisecond)
			raw, err := os.ReadFile(countFile)
			if err != nil {
				t.Fatal(err)
			}
			if got := strings.Count(string(raw), tc.marker); got != 1 {
				t.Fatalf("el hijo recibió %s %d veces (archivo %q)", tc.name, got, raw)
			}
			if got := strings.Count(string(raw), "\n"); got != 1 {
				t.Fatalf("el hijo recibió señales extra (archivo %q)", raw)
			}
			_ = syscall.Kill(childPid, syscall.SIGKILL)
			if _, err := waitHelper(t, cmd, 5*time.Second); err != nil {
				t.Fatal(err)
			}
			assertNoSecret(t, "helper stdout", out.String(), secret)
			assertNoSecret(t, "helper stderr", errb.String(), secret)
		})
	}
}

func TestSignalPropagatedToChild(t *testing.T) {
	cases := []struct {
		name string
		sig  os.Signal
		want int
	}{
		{"SIGTERM", syscall.SIGTERM, 128 + int(syscall.SIGTERM)},
		{"SIGINT", os.Interrupt, 128 + int(syscall.SIGINT)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fx := newFixture(t)
			pidfile := filepath.Join(t.TempDir(), "pid")
			script := `echo $$ > "$1"; exec sleep 30`
			args := []string{"pedir", "--motivo", "hijo", "--env", "TOKEN", "--", "sh", "-c", script, "sh", pidfile}
			cmd, out, errb := startHelper(t, fx, args)
			env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 5*time.Second)
			if err != nil {
				t.Fatalf("helper no creó la solicitud: %v (out=%q err=%q)", err, out.String(), errb.String())
			}
			secret := []byte("secreto-falso-123")
			_, res := approveOne(t, fx, env, secret)
			if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
				t.Fatal(err)
			}
			waitFile(t, pidfile, 5*time.Second)
			raw, err := os.ReadFile(pidfile)
			if err != nil {
				t.Fatal(err)
			}
			pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
			if err != nil || pid <= 0 {
				t.Fatalf("pid inválido: %q", raw)
			}
			start := time.Now()
			if err := cmd.Process.Signal(tc.sig); err != nil {
				t.Fatal(err)
			}
			code, err := waitHelper(t, cmd, 5*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			if time.Since(start) > 4*time.Second {
				t.Fatalf("tardó demasiado en propagar la señal: %v", time.Since(start))
			}
			if code != tc.want {
				t.Fatalf("código %d, quiero %d (out=%q err=%q)", code, tc.want, out.String(), errb.String())
			}
			// El hijo no debe seguir vivo.
			deadline := time.Now().Add(2 * time.Second)
			for {
				err := syscall.Kill(pid, 0)
				if errors.Is(err, syscall.ESRCH) {
					break
				}
				if time.Now().After(deadline) {
					_ = syscall.Kill(pid, syscall.SIGKILL)
					t.Fatalf("el hijo %d sigue vivo", pid)
				}
				time.Sleep(10 * time.Millisecond)
			}
			assertNoSecret(t, "helper stdout", out.String(), secret)
			assertNoSecret(t, "helper stderr", errb.String(), secret)
		})
	}
}

// sessionVars point a process at the user's real desktop session: the agent
// socket under XDG_RUNTIME_DIR, desktop notifications over D-Bus and the
// display. Helper subprocesses run Main with production dependencies, so they
// must never inherit them or tests would pop windows and notifications on the
// developer's screen.
var sessionVars = []string{
	"XDG_RUNTIME_DIR",
	"DBUS_SESSION_BUS_ADDRESS",
	"DISPLAY",
	"WAYLAND_DISPLAY",
}

func isSessionVar(key string) bool {
	for _, v := range sessionVars {
		if key == v {
			return true
		}
	}
	return false
}

// isolatedSessionEnv gives the helper an empty runtime dir (no agent socket)
// and a session bus address that cannot connect.
func isolatedSessionEnv(home string) []string {
	return []string{
		"XDG_RUNTIME_DIR=" + filepath.Join(home, "run"),
		"DBUS_SESSION_BUS_ADDRESS=unix:path=" + filepath.Join(home, "no-bus"),
	}
}
