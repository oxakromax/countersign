// Package runner executes the approved command directly (never through a
// shell), delivers values, redacts child output and propagates signals.
package runner

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"

	"github.com/oxakromax/countersign/cli/internal/envrules"
	"github.com/oxakromax/countersign/cli/internal/redact"
	"github.com/oxakromax/countersign/cli/internal/sigwatch"
)

// outputGrace is how long Run keeps reading after the command exits. Without
// it, a background process that inherited the output would keep csign waiting.
const outputGrace = 2 * time.Second

// EnvVar is one environment variable delivered to the child.
type EnvVar struct {
	Name  string
	Value string
}

// Spec describes the already-resolved command to run.
type Spec struct {
	Path        string
	Args        []string // arguments after argv[0]
	Dir         string
	Env         []EnvVar
	UnsetEnv    []string
	StdinSecret []byte
	HasStdin    bool
}

func buildEnv(vars []EnvVar, unset []string) ([]string, []string, bool) {
	base, removed, pathChanged := envrules.SanitizeInherited(os.Environ())
	filter := make(map[string]bool, len(vars)+len(unset))
	for _, v := range vars {
		filter[envrules.FoldName(v.Name)] = true
	}
	for _, name := range unset {
		filter[envrules.FoldName(name)] = true
	}
	out := make([]string, 0, len(base)+len(vars))
	for _, kv := range base {
		name := kv
		if i := strings.IndexByte(kv, '='); i >= 0 {
			name = kv[:i]
		}
		if filter[envrules.FoldName(name)] {
			continue
		}
		out = append(out, kv)
	}
	for _, v := range vars {
		out = append(out, v.Name+"="+v.Value)
	}
	return out, removed, pathChanged
}

// Run executes the command and returns its exit code (128+signal if it dies
// by signal). A non-nil error means the command could not be started.
func Run(spec Spec, secrets [][]byte, stdout, stderr io.Writer, watcher *sigwatch.Watcher) (int, error) {
	outR := redact.NewWriterMany(stdout, secrets)
	errR := redact.NewWriterMany(stderr, secrets)
	if watcher != nil {
		if sig := watcher.Pending(); sig != nil {
			_ = outR.Close()
			_ = errR.Close()
			return sigwatch.ExitCodeForSignal(sig), nil
		}
	}
	cmd := exec.Command(spec.Path, spec.Args...)
	cmd.Dir = spec.Dir
	env, removed, pathChanged := buildEnv(spec.Env, spec.UnsetEnv)
	cmd.Env = env
	if len(removed) > 0 {
		fmt.Fprintf(stderr, "Aviso: se quitaron variables de entorno heredadas: %s.\n", strings.Join(removed, ", "))
	}
	if pathChanged {
		fmt.Fprintln(stderr, "Aviso: se quitaron entradas vacías o relativas de PATH.")
	}
	if spec.HasStdin {
		cmd.Stdin = bytes.NewReader(spec.StdinSecret)
	}
	cmd.Stdout = outR
	cmd.Stderr = errR
	cmd.WaitDelay = outputGrace
	if err := cmd.Start(); err != nil {
		_ = outR.Close()
		_ = errR.Close()
		return 0, err
	}
	if watcher != nil {
		if sig := watcher.AttachChild(cmd.Process); sig != nil {
			sigwatch.ForwardToChild(cmd.Process.Pid, sig)
		}
	}
	err := cmd.Wait()
	if watcher != nil {
		watcher.DetachChild()
	}
	outCloseErr := outR.Close()
	errCloseErr := errR.Close()
	if cmd.ProcessState != nil {
		code := processExitCode(cmd.ProcessState)
		if errors.Is(err, exec.ErrWaitDelay) {
			fmt.Fprintln(stderr, "Aviso: el comando terminó y dejó procesos en segundo plano; lo que escriban ahora no se muestra.")
		} else if err != nil {
			var ee *exec.ExitError
			if !errors.As(err, &ee) {
				fmt.Fprintln(stderr, "Aviso: hubo un error escribiendo la salida del comando; se devuelve su código real.")
			}
		} else if outCloseErr != nil || errCloseErr != nil {
			fmt.Fprintln(stderr, "Aviso: hubo un error escribiendo la salida del comando; se devuelve su código real.")
		}
		return code, nil
	}
	return 0, err
}

func processExitCode(ps *os.ProcessState) int {
	if ws, ok := ps.Sys().(syscall.WaitStatus); ok {
		if ws.Signaled() {
			return 128 + int(ws.Signal())
		}
		if code := ws.ExitStatus(); code >= 0 {
			return code
		}
	}
	if code := ps.ExitCode(); code >= 0 {
		return code
	}
	return 1
}
