package cli

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/proc"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
	"github.com/oxakromax/vistobueno/cli/internal/runner"
	"github.com/oxakromax/vistobueno/cli/internal/sigwatch"
	"github.com/oxakromax/vistobueno/cli/internal/worker"
)

type requestOptions struct {
	reason  string
	envName string
	envSet  bool
	stdin   bool
	vence   time.Duration
	cmd     []string
}

func parseRequestArgs(args []string) (requestOptions, bool, error) {
	opts := requestOptions{vence: 5 * time.Minute}
	sawSep := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			sawSep = true
			opts.cmd = args[i+1:]
			break
		}
		switch {
		case arg == "--help" || arg == "-h":
			return opts, true, nil
		case arg == "--motivo":
			if i+1 >= len(args) {
				return opts, false, errors.New("falta el valor de --motivo")
			}
			i++
			opts.reason = args[i]
		case strings.HasPrefix(arg, "--motivo="):
			opts.reason = strings.TrimPrefix(arg, "--motivo=")
		case arg == "--env":
			if i+1 >= len(args) {
				return opts, false, errors.New("falta el valor de --env")
			}
			i++
			opts.envName = args[i]
			opts.envSet = true
		case strings.HasPrefix(arg, "--env="):
			opts.envName = strings.TrimPrefix(arg, "--env=")
			opts.envSet = true
		case arg == "--stdin":
			opts.stdin = true
		case arg == "--vence":
			if i+1 >= len(args) {
				return opts, false, errors.New("falta el valor de --vence")
			}
			i++
			d, err := time.ParseDuration(args[i])
			if err != nil {
				return opts, false, errors.New("duración inválida para --vence")
			}
			opts.vence = d
		case strings.HasPrefix(arg, "--vence="):
			d, err := time.ParseDuration(strings.TrimPrefix(arg, "--vence="))
			if err != nil {
				return opts, false, errors.New("duración inválida para --vence")
			}
			opts.vence = d
		default:
			return opts, false, errors.New("opción desconocida")
		}
	}
	if !sawSep {
		return opts, false, errors.New("falta '--' antes del comando")
	}
	if len(opts.cmd) == 0 {
		return opts, false, errors.New("falta el comando después de '--'")
	}
	if strings.TrimSpace(opts.reason) == "" {
		return opts, false, errors.New("falta --motivo TEXTO")
	}
	if opts.vence < 30*time.Second || opts.vence > 900*time.Second {
		return opts, false, errors.New("la vigencia de --vence debe estar entre 30s y 15m")
	}
	return opts, false, nil
}

func (a *app) printRequestHelp(w io.Writer, kind string) {
	if kind == protocolKindApproval {
		fmt.Fprint(w, `Uso: vb aprobar --motivo TEXTO [--vence 5m] -- comando args...

Pide una aprobación sin secreto y, solo si se aprueba, ejecuta el comando.
La vigencia debe estar entre 30s y 15m (por omisión 5m).
`)
		return
	}
	fmt.Fprint(w, `Uso: vb pedir --motivo TEXTO (--env NOMBRE | --stdin) [--vence 5m] -- comando args...

Pide un secreto y, solo si se aprueba, ejecuta el comando entregándolo por la
variable de entorno NOMBRE o por stdin. La vigencia debe estar entre 30s y 15m
(por omisión 5m). No se permite un nombre de variable peligroso.
`)
}

func (a *app) runRequest(kind string, args []string) int {
	opts, help, err := parseRequestArgs(args)
	if help {
		a.printRequestHelp(a.streams.Out, kind)
		return ExitOK
	}
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	if kind == protocolKindApproval {
		if opts.envSet || opts.stdin {
			return a.fail(ExitUsage, "aprobar no acepta --env ni --stdin")
		}
	} else {
		if opts.envSet && opts.stdin {
			return a.fail(ExitUsage, "--env y --stdin son excluyentes")
		}
		if !opts.envSet && !opts.stdin {
			return a.fail(ExitUsage, "debes indicar --env NOMBRE o --stdin")
		}
		if opts.envSet {
			if err := validateEnvName(opts.envName); err != nil {
				return a.fail(ExitUsage, "%s", err.Error())
			}
		}
	}
	resolved, err := exec.LookPath(opts.cmd[0])
	if err != nil {
		return a.fail(ExitUsage, "No se encontró el comando %q.", opts.cmd[0])
	}
	resolved, err = filepath.Abs(resolved)
	if err != nil {
		return a.fail(ExitUsage, "No se pudo resolver la ruta del comando.")
	}
	cwd, err := os.Getwd()
	if err != nil {
		return a.fail(ExitUsage, "No se pudo obtener el directorio actual.")
	}
	host, _ := os.Hostname()
	requester := proc.DetectRequester(a.deps.ProcRoot, os.Getpid())

	cfg, err := config.LoadConfig()
	if err != nil {
		if errors.Is(err, config.ErrNotPaired) {
			return a.fail(ExitUnpaired, "No hay ningún emparejamiento. Ejecuta 'vb emparejar'.")
		}
		if errors.Is(err, config.ErrInvalidIdentity) {
			return a.fail(ExitVerification, "La configuración local no es válida.")
		}
		return a.fail(ExitUnpaired, "No se pudo leer la configuración local.")
	}
	ident, err := config.LoadIdentity(cfg)
	if err != nil {
		if errors.Is(err, config.ErrInvalidIdentity) {
			return a.fail(ExitVerification, "La identidad guardada no pasó la verificación.")
		}
		if errors.Is(err, config.ErrKeyringUnavailable) {
			return a.fail(ExitUnpaired, "El llavero no está disponible.")
		}
		return a.fail(ExitUnpaired, "No hay ningún emparejamiento válido.")
	}
	defer clear(ident.PairSec)
	defer clear([]byte(ident.PCSig))

	client, err := workerClient(cfg.URL, a.deps)
	if err != nil {
		return a.fail(ExitUnpaired, "La URL configurada del Worker no es válida.")
	}
	defer client.CloseIdleConnections()

	label := ""
	if kind == protocolKindSecret {
		if opts.envSet {
			label = opts.envName
		} else {
			label = "stdin"
		}
	}
	now := a.deps.Now()
	command := append([]string{resolved}, opts.cmd[1:]...)
	req := protocol.Request{
		Kind:      kind,
		Label:     label,
		Reason:    opts.reason,
		Command:   command,
		Cwd:       cwd,
		Host:      host,
		Requester: requester,
		CreatedAt: now.Unix(),
		ExpiresAt: now.Add(opts.vence).Unix(),
	}
	env, pending, err := protocol.SealRequest(ident.Keys, ident.PCSig, cfg.Mailbox, req)
	if err != nil {
		return a.fail(ExitVerification, "No se pudo preparar la solicitud.")
	}

	ctx, cancel := context.WithCancel(context.Background())
	watcher := sigwatch.New(cancel)
	defer watcher.Stop()
	defer cancel()

	if sig := watcher.Pending(); sig != nil {
		return sigwatch.ExitCodeForSignal(sig)
	}
	if _, err := client.CreateRequest(ctx, ident.PCToken, cfg.Mailbox, env); err != nil {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		var apiErr *worker.APIError
		if errors.As(err, &apiErr) {
			if apiErr.Status == http.StatusUnauthorized {
				return a.fail(ExitUnpaired, "El Worker rechazó el token; el buzón no existe o no está emparejado.")
			}
			return a.fail(ExitNetwork, "El Worker rechazó la solicitud.")
		}
		if errors.Is(err, worker.ErrBadPayload) {
			return a.fail(ExitNetwork, "El Worker devolvió una respuesta inválida al crear la solicitud.")
		}
		return a.fail(ExitNetwork, "No se pudo crear la solicitud en el Worker.")
	}
	cleaned := false
	cleanup := func() {
		if cleaned {
			return
		}
		cleaned = true
		dctx, dcancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer dcancel()
		_ = client.DeleteRequest(dctx, ident.PCToken, cfg.Mailbox, pending.ID)
	}
	defer cleanup()

	for {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if a.deps.Now().Unix() >= pending.Expires {
			return a.fail(ExitExpired, "La solicitud venció.")
		}
		res, isPending, err := client.GetResponse(ctx, ident.PCToken, cfg.Mailbox, pending.ID)
		if err != nil {
			if sig := watcher.Pending(); sig != nil {
				return sigwatch.ExitCodeForSignal(sig)
			}
			var apiErr *worker.APIError
			if errors.As(err, &apiErr) {
				switch apiErr.Status {
				case http.StatusGone, http.StatusNotFound:
					return a.fail(ExitExpired, "La solicitud venció o ya no existe.")
				case http.StatusUnauthorized:
					return a.fail(ExitUnpaired, "El Worker rechazó el token; el buzón no existe o no está emparejado.")
				default:
					return a.fail(ExitNetwork, "El Worker respondió con un error al esperar la respuesta.")
				}
			}
			if errors.Is(err, worker.ErrBadPayload) {
				return a.fail(ExitVerification, "La respuesta del Worker no se pudo verificar; no se ejecutó el comando.")
			}
			if errors.Is(err, context.Canceled) {
				return a.fail(ExitNetwork, "La espera fue cancelada.")
			}
			return a.fail(ExitNetwork, "No se pudo obtener la respuesta del Worker.")
		}
		if isPending {
			if err := a.sleep(ctx, a.deps.PendingDelay); err != nil {
				if sig := watcher.Pending(); sig != nil {
					return sigwatch.ExitCodeForSignal(sig)
				}
				return a.fail(ExitNetwork, "La espera fue cancelada.")
			}
			continue
		}
		if a.deps.Now().Unix() >= pending.Expires {
			return a.fail(ExitExpired, "La solicitud venció.")
		}
		decision, secret, err := pending.OpenResponse(ident.Keys, ident.PhoneSPKI, *res, a.deps.Now())
		if err != nil {
			return a.fail(ExitVerification, "La respuesta no pasó la verificación; no se ejecutó el comando.")
		}
		if decision == protocol.Deny {
			return a.fail(ExitDenied, "La solicitud fue rechazada por el celular.")
		}
		if decision != protocol.Approve {
			return a.fail(ExitVerification, "La respuesta no pasó la verificación; no se ejecutó el comando.")
		}
		if kind == protocolKindSecret {
			if opts.envSet && bytes.IndexByte(secret, 0) >= 0 {
				clear(secret)
				return a.fail(ExitVerification, "El secreto contiene un byte NUL y no se puede pasar por variable de entorno.")
			}
			if len(secret) < 4 {
				fmt.Fprintln(a.streams.Err, "Aviso: el secreto tiene menos de 4 caracteres; no se ocultará en la salida del comando.")
			}
		}
		cleanup()
		spec := runner.Spec{Path: resolved, Args: opts.cmd[1:], Dir: cwd}
		if kind == protocolKindSecret {
			if opts.envSet {
				spec.EnvName = opts.envName
			} else {
				spec.StdinSecret = true
			}
		}
		defer clear(secret)
		code, err := runner.Run(spec, secret, a.streams.Out, a.streams.Err, watcher)
		if err != nil {
			return a.fail(ExitUsage, "No se pudo ejecutar el comando %q.", resolved)
		}
		return code
	}
}
