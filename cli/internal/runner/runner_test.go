package runner

import (
	"bytes"
	"errors"
	"os/exec"
	"strings"
	"testing"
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
