package runner

import (
	"bytes"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"testing"
	"time"
)

type failWriter struct{}

func (failWriter) Write([]byte) (int, error) { return 0, errors.New("fallo de escritura") }

func TestWriteErrorReturnsProcessCode(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Fatal(err)
	}
	spec := Spec{Path: sh, Args: []string{"-c", "echo hola"}, Dir: t.TempDir()}
	var errBuf bytes.Buffer
	code, runErr := Run(spec, nil, failWriter{}, &errBuf, nil)
	if runErr != nil {
		t.Fatalf("devolvió error de arranque: %v", runErr)
	}
	if code != 0 {
		t.Fatalf("código %d, quiero 0", code)
	}
	if !strings.Contains(errBuf.String(), "Aviso") {
		t.Fatalf("no avisó del error de escritura: %q", errBuf.String())
	}
}

func TestWriteErrorWithNonZeroExitReturnsProcessCode(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Fatal(err)
	}
	spec := Spec{Path: sh, Args: []string{"-c", "echo hola; exit 7"}, Dir: t.TempDir()}
	var errBuf bytes.Buffer
	code, runErr := Run(spec, nil, failWriter{}, &errBuf, nil)
	if runErr != nil {
		t.Fatalf("devolvió error de arranque: %v", runErr)
	}
	if code != 7 {
		t.Fatalf("código %d, quiero 7", code)
	}
}

func TestBackgroundProcessDoesNotHoldRun(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Fatal(err)
	}
	// Go solo distingue este caso si el comando terminó bien: con otro código
	// se devuelve ese código, sin aviso.
	for _, tc := range []struct {
		exit   int
		notice bool
	}{{0, true}, {3, false}} {
		script := fmt.Sprintf("sleep 20 & echo listo; exit %d", tc.exit)
		spec := Spec{Path: sh, Args: []string{"-c", script}, Dir: t.TempDir()}
		var outBuf, errBuf bytes.Buffer
		start := time.Now()
		code, runErr := Run(spec, nil, &outBuf, &errBuf, nil)
		if runErr != nil || code != tc.exit {
			t.Fatalf("código %d, error %v; quiero %d", code, runErr, tc.exit)
		}
		if elapsed := time.Since(start); elapsed > 10*time.Second {
			t.Fatalf("esperó al proceso en segundo plano: %v", elapsed)
		}
		if outBuf.String() != "listo\n" {
			t.Fatalf("salida %q", outBuf.String())
		}
		if strings.Contains(errBuf.String(), "segundo plano") != tc.notice || strings.Contains(errBuf.String(), "error escribiendo") {
			t.Fatalf("salida %d: aviso inesperado: %q", tc.exit, errBuf.String())
		}
	}
}

func TestInheritedEnvSanitized(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("LD_PRELOAD", "valor-ld-secreto")
	t.Setenv("BASH_FUNC_x%%", "() { echo malo; }")
	t.Setenv("GIT_CONFIG_GLOBAL", "/tmp/gitconfig-malo")
	t.Setenv("GIT_CONFIG_COUNT", "1")
	t.Setenv("GIT_PROXY_COMMAND", "/tmp/proxy-malo")
	t.Setenv("NODE_ENV", "produccion")
	t.Setenv("PNPM_HOME", "/tmp/pnpm-home")
	t.Setenv("NODE_AUTH_TOKEN", "token-node-falso")
	t.Setenv("PATH", "/usr/bin::relativo:bin:/bin")
	var out, errb bytes.Buffer
	code, runErr := Run(Spec{Path: sh, Args: []string{"-c", "env"}, Dir: t.TempDir()}, nil, &out, &errb, nil)
	if runErr != nil || code != 0 {
		t.Fatalf("código %d err %v", code, runErr)
	}
	envOut := out.String()
	for _, want := range []string{
		"NODE_ENV=produccion",
		"PNPM_HOME=/tmp/pnpm-home",
		"NODE_AUTH_TOKEN=token-node-falso",
		"PATH=/usr/bin:/bin",
	} {
		if !strings.Contains(envOut, want) {
			t.Errorf("falta %q en el entorno del hijo", want)
		}
	}
	for _, forbidden := range []string{
		"LD_PRELOAD=", "BASH_FUNC_x%%=", "GIT_CONFIG_GLOBAL=", "GIT_CONFIG_COUNT=", "GIT_PROXY_COMMAND=",
	} {
		if strings.Contains(envOut, forbidden) {
			t.Errorf("el hijo heredó %q", forbidden)
		}
	}
	warn := errb.String()
	for _, name := range []string{"LD_PRELOAD", "BASH_FUNC_x%%", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_COUNT", "GIT_PROXY_COMMAND", "PATH"} {
		if !strings.Contains(warn, name) {
			t.Errorf("el aviso no nombra %q: %q", name, warn)
		}
	}
	for _, value := range []string{"valor-ld-secreto", "/tmp/gitconfig-malo", "/tmp/proxy-malo", "relativo", "echo malo"} {
		if strings.Contains(warn, value) {
			t.Errorf("el aviso incluyó un valor (%q): %q", value, warn)
		}
	}
}

func TestStartFailureStillReturnsError(t *testing.T) {
	spec := Spec{Path: "/ruta/que/no/existe", Dir: t.TempDir()}
	var out bytes.Buffer
	code, err := Run(spec, nil, &out, &out, nil)
	if err == nil {
		t.Fatal("no devolvió error de arranque")
	}
	if code != 0 {
		t.Fatalf("código %d, quiero 0 con error", code)
	}
}
