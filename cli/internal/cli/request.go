package cli

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/oxakromax/countersign/cli/internal/agent"
	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/desktop"
	"github.com/oxakromax/countersign/cli/internal/envrules"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/proc"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/runner"
	"github.com/oxakromax/countersign/cli/internal/sigwatch"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

type requestMode int

const (
	modePedir requestMode = iota
	modeAprobar
	modePreguntar
)

type inputSpec struct {
	Name  string
	Type  string
	Saved string
	Label string
	Stdin bool
}

type labelSpec struct {
	Name string
	Desc string
}

type requestOptions struct {
	mode       requestMode
	reason     string
	inputs     []inputSpec
	vence      time.Duration
	cmd        []string
	hasCmd     bool
	stdinIndex int
	proof      bool
}

func splitFlag(arg string) (name, val string, hasVal bool) {
	if strings.HasPrefix(arg, "--") {
		if idx := strings.IndexByte(arg, '='); idx > 2 {
			return arg[:idx], arg[idx+1:], true
		}
	}
	return arg, "", false
}

func flagValue(args []string, i *int, flag, val string, hasVal bool) (string, error) {
	if hasVal {
		return val, nil
	}
	if *i+1 >= len(args) {
		return "", fmt.Errorf("falta el valor de %s", flag)
	}
	*i++
	return args[*i], nil
}

func parseFieldValue(raw string) (name, saved string, err error) {
	if idx := strings.IndexByte(raw, '='); idx >= 0 {
		name = raw[:idx]
		rest := raw[idx+1:]
		if !strings.HasPrefix(rest, "@") {
			return "", "", errors.New("no se permiten valores literales; usa @credencial")
		}
		saved = rest[1:]
		if err := validateSavedName(saved); err != nil {
			return "", "", err
		}
	} else {
		name = raw
	}
	return name, saved, nil
}

func parseStdinSaved(hasVal bool, val string) (string, error) {
	if !hasVal {
		return "", nil
	}
	if !strings.HasPrefix(val, "@") {
		return "", errors.New("--stdin no admite valores literales; usa @credencial")
	}
	saved := val[1:]
	if err := validateSavedName(saved); err != nil {
		return "", err
	}
	return saved, nil
}

func parseLabelValue(raw string) (labelSpec, error) {
	idx := strings.IndexByte(raw, '=')
	if idx <= 0 {
		return labelSpec{}, errors.New("formato de --etiqueta inválido; usa NOMBRE=descripción")
	}
	name := raw[:idx]
	desc := raw[idx+1:]
	if !inputNameRE.MatchString(name) {
		return labelSpec{}, errors.New("nombre de etiqueta inválido")
	}
	if !utf8.ValidString(desc) || utf8.RuneCountInString(desc) > 80 {
		return labelSpec{}, errors.New("etiqueta inválida; máximo 80 caracteres")
	}
	return labelSpec{Name: name, Desc: desc}, nil
}

func addInput(inputs *[]inputSpec, in inputSpec) error {
	if len(*inputs) >= protocol.MaxInputs {
		return errors.New("se permiten como máximo 8 campos")
	}
	for _, existing := range *inputs {
		if existing.Name == in.Name {
			return errors.New("nombre de campo repetido")
		}
	}
	*inputs = append(*inputs, in)
	return nil
}

func applyLabels(inputs []inputSpec, labels []labelSpec) error {
	for _, l := range labels {
		found := false
		for i := range inputs {
			if inputs[i].Name == l.Name {
				inputs[i].Label = l.Desc
				found = true
				break
			}
		}
		if !found {
			return errors.New("etiqueta para un campo inexistente")
		}
	}
	return nil
}

func validateVence(d time.Duration) error {
	if d < 30*time.Second || d > 900*time.Second {
		return errors.New("la vigencia de --vence debe estar entre 30s y 15m")
	}
	return nil
}

func parsePedirArgs(args []string) (requestOptions, bool, error) {
	opts := requestOptions{mode: modePedir, vence: 5 * time.Minute, stdinIndex: -1}
	var labels []labelSpec
	sawSep := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			sawSep = true
			opts.cmd = args[i+1:]
			break
		}
		if arg == "--help" || arg == "-h" {
			return opts, true, nil
		}
		name, val, hasVal := splitFlag(arg)
		switch name {
		case "--motivo":
			v, err := flagValue(args, &i, "--motivo", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			opts.reason = v
		case "--env", "--texto":
			v, err := flagValue(args, &i, name, val, hasVal)
			if err != nil {
				return opts, false, err
			}
			fieldName, saved, err := parseFieldValue(v)
			if err != nil {
				return opts, false, err
			}
			typ := protocol.TypeSecret
			if name == "--env" {
				if err := validateEnvName(fieldName); err != nil {
					return opts, false, err
				}
			} else {
				typ = protocol.TypeText
				if err := validateInputName(fieldName); err != nil {
					return opts, false, err
				}
			}
			if err := addInput(&opts.inputs, inputSpec{Name: fieldName, Type: typ, Saved: saved}); err != nil {
				return opts, false, err
			}
		case "--stdin":
			if opts.stdinIndex >= 0 {
				return opts, false, errors.New("solo se permite un --stdin")
			}
			saved, err := parseStdinSaved(hasVal, val)
			if err != nil {
				return opts, false, err
			}
			in := inputSpec{Name: "STDIN", Type: protocol.TypeSecret, Saved: saved, Stdin: true}
			if err := addInput(&opts.inputs, in); err != nil {
				return opts, false, err
			}
			opts.stdinIndex = len(opts.inputs) - 1
		case "--etiqueta":
			v, err := flagValue(args, &i, "--etiqueta", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			l, err := parseLabelValue(v)
			if err != nil {
				return opts, false, err
			}
			labels = append(labels, l)
		case "--vence":
			v, err := flagValue(args, &i, "--vence", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			d, err := time.ParseDuration(v)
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
	if err := validateVence(opts.vence); err != nil {
		return opts, false, err
	}
	if len(opts.inputs) == 0 {
		return opts, false, errors.New("debes indicar al menos un campo (--env, --texto o --stdin)")
	}
	if len(opts.inputs) > protocol.MaxInputs {
		return opts, false, errors.New("se permiten como máximo 8 campos")
	}
	if err := applyLabels(opts.inputs, labels); err != nil {
		return opts, false, err
	}
	opts.hasCmd = true
	return opts, false, nil
}

func parseAprobarArgs(args []string) (requestOptions, bool, error) {
	opts := requestOptions{mode: modeAprobar, vence: 5 * time.Minute, stdinIndex: -1}
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			opts.cmd = args[i+1:]
			if len(opts.cmd) == 0 {
				return opts, false, errors.New("falta el comando después de '--'")
			}
			opts.hasCmd = true
			break
		}
		if arg == "--help" || arg == "-h" {
			return opts, true, nil
		}
		name, val, hasVal := splitFlag(arg)
		switch name {
		case "--motivo":
			v, err := flagValue(args, &i, "--motivo", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			opts.reason = v
		case "--vence":
			v, err := flagValue(args, &i, "--vence", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			d, err := time.ParseDuration(v)
			if err != nil {
				return opts, false, errors.New("duración inválida para --vence")
			}
			opts.vence = d
		case "--comprobante":
			if hasVal {
				return opts, false, errors.New("--comprobante no lleva valor")
			}
			opts.proof = true
		case "--env", "--texto", "--stdin", "--etiqueta":
			return opts, false, errors.New("aprobar no acepta campos")
		default:
			return opts, false, errors.New("opción desconocida")
		}
	}
	if strings.TrimSpace(opts.reason) == "" {
		return opts, false, errors.New("falta --motivo TEXTO")
	}
	if err := validateVence(opts.vence); err != nil {
		return opts, false, err
	}
	return opts, false, nil
}

func parsePreguntarArgs(args []string) (requestOptions, bool, error) {
	opts := requestOptions{mode: modePreguntar, vence: 5 * time.Minute, stdinIndex: -1}
	var labels []labelSpec
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			return opts, false, errors.New("preguntar no ejecuta comandos")
		}
		if arg == "--help" || arg == "-h" {
			return opts, true, nil
		}
		name, val, hasVal := splitFlag(arg)
		switch name {
		case "--motivo":
			v, err := flagValue(args, &i, "--motivo", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			opts.reason = v
		case "--texto":
			v, err := flagValue(args, &i, "--texto", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			fieldName, saved, err := parseFieldValue(v)
			if err != nil {
				return opts, false, err
			}
			if err := validateInputName(fieldName); err != nil {
				return opts, false, err
			}
			if err := addInput(&opts.inputs, inputSpec{Name: fieldName, Type: protocol.TypeText, Saved: saved}); err != nil {
				return opts, false, err
			}
		case "--env", "--stdin":
			return opts, false, errors.New("preguntar no acepta campos secretos")
		case "--vence":
			v, err := flagValue(args, &i, "--vence", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			d, err := time.ParseDuration(v)
			if err != nil {
				return opts, false, errors.New("duración inválida para --vence")
			}
			opts.vence = d
		case "--etiqueta":
			v, err := flagValue(args, &i, "--etiqueta", val, hasVal)
			if err != nil {
				return opts, false, err
			}
			l, err := parseLabelValue(v)
			if err != nil {
				return opts, false, err
			}
			labels = append(labels, l)
		default:
			return opts, false, errors.New("opción desconocida")
		}
	}
	if strings.TrimSpace(opts.reason) == "" {
		return opts, false, errors.New("falta --motivo TEXTO")
	}
	if len(opts.inputs) == 0 {
		return opts, false, errors.New("debes indicar al menos un --texto")
	}
	if len(opts.inputs) > protocol.MaxInputs {
		return opts, false, errors.New("se permiten como máximo 8 campos")
	}
	if err := validateVence(opts.vence); err != nil {
		return opts, false, err
	}
	if err := applyLabels(opts.inputs, labels); err != nil {
		return opts, false, err
	}
	return opts, false, nil
}

func (a *app) printPedirHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign pedir --motivo TEXTO [--env NOMBRE[=@credencial]]... [--texto NOMBRE[=@credencial]]...
              [--stdin[=@credencial]] [--etiqueta NOMBRE=descripción]... [--vence 5m] -- comando args...

Pide de 1 a 8 campos y, solo si se aprueba, ejecuta el comando.
--env pide un secreto y lo entrega por variable de entorno.
--texto pide un texto visible y lo entrega por variable de entorno.
--stdin (máximo uno, campo STDIN) entrega su secreto por la entrada estándar.
Sin --stdin, el comando recibe una entrada estándar vacía.
@credencial sugiere usar una credencial guardada en el celular; no se admiten
valores literales. La vigencia de --vence debe estar entre 30s y 15m.
El motivo, los argumentos, la carpeta y las etiquetas deben ser UTF-8 válido.
Se verifica el SHA-256 del ejecutable al pedir y otra vez antes de ejecutar; si
cambia o no se puede leer, no se ejecuta (código 123). La carpeta se resuelve a
su ruta real sin confiar en $PWD. El entorno heredado se limpia de variables
peligrosas y de entradas vacías o relativas de PATH, avisando por stderr solo
con los nombres.
`)
}

func (a *app) printAprobarHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign aprobar --motivo TEXTO [--vence 5m] [--comprobante] [-- comando args...]

Pide una aprobación sin campos. Si se indica un comando, lo ejecuta al aprobar;
sin comando, sale con 0 si se aprueba y 120 si se rechaza. El comando recibe
una entrada estándar vacía. Se verifica el SHA-256 del ejecutable al pedir
y antes de ejecutar. La vigencia de --vence debe estar entre 30s y 15m.

Con --comprobante no ejecuta el comando: solo lo muestra en el celular y, al
aprobarse, imprime por stdout un objeto JSON con la solicitud exacta y la
respuesta firmada, para que otro programa (por ejemplo root-lease, como root)
verifique la firma por su cuenta. Solo se puede aprobar desde el celular.
`)
}

func (a *app) printPreguntarHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign preguntar --motivo TEXTO --texto NOMBRE[=@credencial]... [--etiqueta NOMBRE=descripción]... [--vence 5m]

Sin comando: pide de 1 a 8 campos de texto y, si se aprueba, imprime por stdout
un objeto JSON {"NOMBRE":"valor"} solo con esos campos. No acepta campos secretos
(--env ni --stdin) ni valores literales. La vigencia de --vence debe estar entre
30s y 15m.
`)
}

func (a *app) runPedir(args []string) int {
	opts, help, err := parsePedirArgs(args)
	if help {
		a.printPedirHelp(a.streams.Out)
		return ExitOK
	}
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	return a.executeRequest(opts)
}

func (a *app) runAprobar(args []string) int {
	opts, help, err := parseAprobarArgs(args)
	if help {
		a.printAprobarHelp(a.streams.Out)
		return ExitOK
	}
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	return a.executeRequest(opts)
}

func (a *app) runPreguntar(args []string) int {
	opts, help, err := parsePreguntarArgs(args)
	if help {
		a.printPreguntarHelp(a.streams.Out)
		return ExitOK
	}
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	return a.executeRequest(opts)
}

func (a *app) retryableWaitError(err error) bool {
	var apiErr *worker.APIError
	if errors.As(err, &apiErr) {
		return apiErr.Status == http.StatusTooManyRequests ||
			(apiErr.Status >= 500 && apiErr.Status <= 599)
	}
	return errors.Is(err, worker.ErrNetwork) || errors.Is(err, context.DeadlineExceeded)
}

func stdinIsPipeOrFile(in io.Reader) bool {
	f, ok := in.(*os.File)
	if !ok {
		return false
	}
	st, err := f.Stat()
	if err != nil {
		return false
	}
	mode := st.Mode()
	return mode&os.ModeNamedPipe != 0 || mode.IsRegular()
}

func (a *app) warnStdinDiscarded() {
	if stdinIsPipeOrFile(a.streams.In) {
		fmt.Fprintln(a.streams.Err, "Aviso: sin --stdin, el comando no recibirá la entrada estándar de csign (recibirá una vacía); lo que entra por stdin no se ve en el celular.")
	}
}

func realCwd() (string, error) {
	wd, err := os.Getwd()
	if err != nil {
		return "", err
	}
	real, err := filepath.EvalSymlinks(wd)
	if err != nil {
		return "", err
	}
	abs, err := filepath.Abs(real)
	if err != nil {
		return "", err
	}
	return abs, nil
}

func hashExecutable(path string) ([32]byte, error) {
	var out [32]byte
	f, err := os.Open(path)
	if err != nil {
		return out, err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return out, err
	}
	copy(out[:], h.Sum(nil))
	return out, nil
}

// safeForBatch reports whether path with args runs exactly as shown on the
// phone. Windows runs .bat and .cmd files through cmd.exe, which interprets
// these characters even when they are quoted, so an argument could run another
// command.
func safeForBatch(path string, args []string) bool {
	switch strings.ToLower(filepath.Ext(strings.TrimRight(path, ". "))) {
	case ".bat", ".cmd":
	default:
		return true
	}
	for _, s := range append([]string{path}, args...) {
		if strings.ContainsAny(s, "\"%&|<>^!\r\n") {
			return false
		}
	}
	return true
}

func (a *app) executeRequest(opts requestOptions) int {
	if !utf8.ValidString(opts.reason) {
		return a.fail(ExitUsage, "El motivo no es UTF-8 válido.")
	}
	for _, arg := range opts.cmd {
		if !utf8.ValidString(arg) {
			return a.fail(ExitUsage, "Un argumento del comando no es UTF-8 válido.")
		}
	}
	for _, in := range opts.inputs {
		if !utf8.ValidString(in.Label) {
			return a.fail(ExitUsage, "Una etiqueta no es UTF-8 válida.")
		}
	}
	cwd, err := realCwd()
	if err != nil {
		return a.fail(ExitUsage, "No se pudo obtener el directorio actual.")
	}
	if !utf8.ValidString(cwd) {
		return a.fail(ExitUsage, "La carpeta actual no es UTF-8 válida.")
	}
	resolved := ""
	var exeHash [32]byte
	if opts.hasCmd {
		p, err := exec.LookPath(opts.cmd[0])
		if err != nil {
			return a.fail(ExitUsage, "No se encontró el comando %q.", opts.cmd[0])
		}
		resolved, err = filepath.Abs(p)
		if err != nil {
			return a.fail(ExitUsage, "No se pudo resolver la ruta del comando.")
		}
		if !utf8.ValidString(resolved) {
			return a.fail(ExitUsage, "La ruta del comando no es UTF-8 válida.")
		}
		if runtime.GOOS == "windows" && !safeForBatch(resolved, opts.cmd[1:]) {
			return a.fail(ExitUsage, "%q es un script de cmd.exe y sus argumentos tienen caracteres que cmd.exe interpreta (\" %% & | < > ^ ! o saltos de línea). Ejecuta el programa directamente (por ejemplo, node).", opts.cmd[0])
		}
		exeHash, err = hashExecutable(resolved)
		if err != nil {
			return a.fail(ExitVerification, "No se puede leer el ejecutable para calcular su huella; no se pidió nada.")
		}
	}
	rawHost, _ := a.deps.Hostname()
	// Igual que al emparejar: el celular compara este nombre con el del PC.
	host := pairing.DeviceName(rawHost)
	requester := proc.DetectRequester(a.deps.ProcRoot, os.Getpid())

	inputs := make([]protocol.Input, len(opts.inputs))
	names := make(map[string]bool, len(opts.inputs))
	for i, in := range opts.inputs {
		// On Windows TOKEN and Token are the same variable.
		if folded := envrules.FoldName(in.Name); names[folded] {
			return a.fail(ExitUsage, "Los campos de la solicitud no son válidos.")
		} else {
			names[folded] = true
		}
		inputs[i] = protocol.Input{Name: in.Name, Label: in.Label, Type: in.Type, Saved: in.Saved}
	}
	if !protocol.ValidInputs(inputs) {
		return a.fail(ExitUsage, "Los campos de la solicitud no son válidos.")
	}
	command := []string{}
	if opts.hasCmd {
		command = append([]string{resolved}, opts.cmd[1:]...)
	}

	cfg, err := config.LoadConfig()
	if err != nil {
		if errors.Is(err, config.ErrNotPaired) {
			return a.fail(ExitUnpaired, "No hay ningún emparejamiento. Ejecuta 'csign emparejar'.")
		}
		if errors.Is(err, config.ErrInvalidIdentity) {
			return a.fail(ExitVerification, "La configuración local no es válida.")
		}
		return a.fail(ExitUnpaired, "No se pudo leer la configuración local.")
	}

	ctx, cancel := context.WithCancel(context.Background())
	watcher := sigwatch.New(cancel)
	defer watcher.Stop()
	defer cancel()

	deliver := func(reqInputs []protocol.Input, values []string, cleanup func()) int {
		switch opts.mode {
		case modePreguntar:
			result := make(map[string]string, len(reqInputs))
			for i, in := range reqInputs {
				if in.Type != protocol.TypeText {
					return a.fail(ExitVerification, "La respuesta no pasó la verificación.")
				}
				result[in.Name] = values[i]
			}
			cleanup()
			enc := json.NewEncoder(a.streams.Out)
			enc.SetEscapeHTML(false)
			if err := enc.Encode(result); err != nil {
				return a.fail(ExitVerification, "No se pudo imprimir la respuesta.")
			}
			return ExitOK
		case modeAprobar:
			cleanup()
			if !opts.hasCmd {
				return ExitOK
			}
			if cur, err := hashExecutable(resolved); err != nil || cur != exeHash {
				return a.fail(ExitVerification, "El ejecutable cambió o ya no se puede leer desde que se pidió; no se ejecutó el comando.")
			}
			a.warnStdinDiscarded()
			spec := runner.Spec{Path: resolved, Args: opts.cmd[1:], Dir: cwd}
			code, err := runner.Run(spec, nil, a.streams.Out, a.streams.Err, watcher)
			if err != nil {
				return a.fail(ExitUsage, "No se pudo ejecutar el comando %q.", resolved)
			}
			return code
		default:
			var envVars []runner.EnvVar
			var secrets [][]byte
			var stdinSecret []byte
			hasStdin := false
			for i, in := range reqInputs {
				val := values[i]
				switch in.Type {
				case protocol.TypeSecret:
					b := []byte(val)
					secrets = append(secrets, b)
					if opts.stdinIndex == i {
						stdinSecret = b
						hasStdin = true
						continue
					}
					if bytes.IndexByte(b, 0) >= 0 {
						return a.fail(ExitVerification, "El secreto contiene un byte NUL y no se puede pasar por variable de entorno.")
					}
					envVars = append(envVars, runner.EnvVar{Name: in.Name, Value: val})
				case protocol.TypeText:
					if bytes.IndexByte([]byte(val), 0) >= 0 {
						return a.fail(ExitVerification, "Un valor contiene un byte NUL y no se puede pasar por variable de entorno.")
					}
					envVars = append(envVars, runner.EnvVar{Name: in.Name, Value: val})
				default:
					return a.fail(ExitVerification, "La respuesta no pasó la verificación.")
				}
			}
			for _, s := range secrets {
				if len(s) < 4 {
					fmt.Fprintln(a.streams.Err, "Aviso: uno o más secretos tienen menos de 4 caracteres; no se ocultarán en la salida del comando.")
					break
				}
			}
			cleanup()
			spec := runner.Spec{
				Path:        resolved,
				Args:        opts.cmd[1:],
				Dir:         cwd,
				Env:         envVars,
				StdinSecret: stdinSecret,
				HasStdin:    hasStdin,
			}
			if hasStdin {
				spec.UnsetEnv = []string{"STDIN"}
			} else {
				a.warnStdinDiscarded()
			}
			if cur, err := hashExecutable(resolved); err != nil || cur != exeHash {
				return a.fail(ExitVerification, "El ejecutable cambió o ya no se puede leer desde que se pidió; no se ejecutó el comando.")
			}
			code, err := runner.Run(spec, secrets, a.streams.Out, a.streams.Err, watcher)
			if err != nil {
				return a.fail(ExitUsage, "No se pudo ejecutar el comando %q.", resolved)
			}
			return code
		}
	}

	// Si el agente local tiene todos los valores recordados, se usan sin
	// contactar al Worker ni al celular. Cualquier fallo del agente se avisa
	// sin detalles y se sigue el flujo normal.
	if a.deps.Agent != nil && len(inputs) > 0 {
		vals, ok, err := a.deps.Agent.Lookup(ctx, cfg.Mailbox, inputs)
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if err != nil {
			fmt.Fprintln(a.streams.Err, "Aviso: no se pudieron consultar los valores recordados en este PC.")
		} else if ok {
			if len(vals) != len(inputs) || !allInputsSaved(inputs) {
				fmt.Fprintln(a.streams.Err, "Aviso: no se pudieron usar los valores recordados en este PC.")
			} else {
				fmt.Fprintln(a.streams.Err, "Usando valores recordados en este PC.")
				return deliver(inputs, vals, func() {})
			}
		}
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
	defer clear(ident.Root)
	defer clear([]byte(ident.PCSig))

	client, err := workerClient(cfg.URL, a.deps)
	if err != nil {
		return a.fail(ExitUnpaired, "La URL configurada del Worker no es válida.")
	}
	defer client.CloseIdleConnections()

	now := a.deps.Now()
	req := protocol.Request{
		V:         protocol.VersionV2,
		Reason:    opts.reason,
		Command:   command,
		Inputs:    inputs,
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

	if sig := watcher.Pending(); sig != nil {
		return sigwatch.ExitCodeForSignal(sig)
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
	closeNotice := a.showPendingNotice(req, pending.Expires)
	defer closeNotice()

	var savedAutoKey []byte
	if cfg.AutoKey != "" {
		if b, err := protocol.UnB64(cfg.AutoKey); err == nil {
			savedAutoKey = b
		}
	}

	// Con la bóveda del escritorio abierta, este mismo PC también ofrece una
	// ventana para responder. Gana la primera respuesta; la otra se cancela.
	pollCtx, pollCancel := context.WithCancel(ctx)
	defer pollCancel()
	localCtx, stopLocal := context.WithCancel(ctx)
	defer stopLocal()
	localDone := make(chan agent.LocalDecision, 1)
	if a.deps.Local != nil && !opts.proof { // el escritorio no puede firmar un comprobante
		lreq := agent.LocalRequest{
			Mailbox:   cfg.Mailbox,
			Reason:    req.Reason,
			Requester: req.Requester,
			Command:   req.Command,
			Cwd:       req.Cwd,
			Inputs:    pending.Inputs,
			Expires:   time.Unix(pending.Expires, 0),
		}
		// Si todo lo pedido son credenciales guardadas, el celular puede
		// entregarlas solo: el escritorio espera lo mismo que el aviso para no
		// abrir una ventana que se cerraría sola un segundo después.
		var localDelay time.Duration
		if allInputsSaved(pending.Inputs) {
			localDelay = a.deps.NoticeDelay
		}
		go func() {
			if localDelay > 0 {
				t := time.NewTimer(localDelay)
				select {
				case <-t.C:
				case <-localCtx.Done():
					t.Stop()
					return
				}
			}
			d, err := a.deps.Local.ApproveLocal(localCtx, lreq)
			if err == nil && localCtx.Err() == nil {
				localDone <- d
				pollCancel()
			}
		}()
	}
	checkLocal := func() (int, bool) {
		select {
		case d := <-localDone:
			if !d.Approved {
				return a.fail(ExitDenied, "La solicitud fue rechazada en el escritorio de este PC."), true
			}
			if len(d.Values) != len(pending.Inputs) {
				return a.fail(ExitVerification, "La respuesta del escritorio no pasó la verificación; no se ejecutó el comando."), true
			}
			fmt.Fprintln(a.streams.Err, "Aprobado en el escritorio de este PC.")
			return deliver(pending.Inputs, d.Values, cleanup), true
		default:
			return 0, false
		}
	}

	var waitBackoff time.Duration
	pendingDelay := a.deps.PendingDelay
	for {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if code, ok := checkLocal(); ok {
			return code
		}
		if a.deps.Now().Unix() >= pending.Expires {
			return a.fail(ExitExpired, "La solicitud venció.")
		}
		asked := time.Now()
		res, isPending, err := client.GetResponse(pollCtx, ident.PCToken, cfg.Mailbox, pending.ID)
		if err != nil {
			if code, ok := checkLocal(); ok {
				return code
			}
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
				}
			}
			if errors.Is(err, worker.ErrBadPayload) {
				return a.fail(ExitVerification, "La respuesta del Worker no se pudo verificar; no se ejecutó el comando.")
			}
			if a.retryableWaitError(err) {
				if a.deps.Now().Unix() >= pending.Expires {
					return a.fail(ExitExpired, "La solicitud venció.")
				}
				base := a.deps.RetryBase
				if base <= 0 {
					base = 200 * time.Millisecond
				}
				if base > 10*time.Second {
					base = 10 * time.Second
				}
				if waitBackoff == 0 {
					waitBackoff = base
				} else {
					waitBackoff *= 2
					if waitBackoff > 10*time.Second {
						waitBackoff = 10 * time.Second
					}
				}
				sleepDur := waitBackoff
				var apiErr *worker.APIError
				if errors.As(err, &apiErr) && apiErr.Status == http.StatusTooManyRequests && apiErr.RetryAfter > sleepDur {
					sleepDur = apiErr.RetryAfter
				}
				remaining := time.Duration(pending.Expires-a.deps.Now().Unix()) * time.Second
				if remaining > 0 && remaining < sleepDur {
					sleepDur = remaining
				}
				if err := a.sleep(pollCtx, sleepDur); err != nil {
					if code, ok := checkLocal(); ok {
						return code
					}
					if sig := watcher.Pending(); sig != nil {
						return sigwatch.ExitCodeForSignal(sig)
					}
					return a.fail(ExitNetwork, "La espera fue cancelada.")
				}
				continue
			}
			if errors.Is(err, context.Canceled) {
				return a.fail(ExitNetwork, "La espera fue cancelada.")
			}
			return a.fail(ExitNetwork, "No se pudo obtener la respuesta del Worker.")
		}
		waitBackoff = 0
		if isPending {
			// Un 204 inmediato es que el Worker ya no espera por este buzón: se
			// consulta cada vez más espaciado para no gastar el cupo.
			if time.Since(asked) < time.Second {
				pendingDelay = min(2*pendingDelay, 4*time.Second)
			} else {
				pendingDelay = a.deps.PendingDelay
			}
			if err := a.sleep(pollCtx, pendingDelay); err != nil {
				if code, ok := checkLocal(); ok {
					return code
				}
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
		// Llegó la respuesta del celular: se cierra la ventana del escritorio.
		stopLocal()
		result, err := pending.OpenResponseV2(ident.Keys, ident.PhoneSPKI, savedAutoKey, *res, a.deps.Now())
		if err != nil {
			return a.fail(ExitVerification, "La respuesta no pasó la verificación; no se ejecutó el comando.")
		}
		if res.Sync && a.deps.SyncHint != nil {
			a.deps.SyncHint()
		}
		if result.Decision == protocol.Deny {
			return a.fail(ExitDenied, "La solicitud fue rechazada por el celular.")
		}
		if result.Decision != protocol.Approve {
			return a.fail(ExitVerification, "La respuesta no pasó la verificación; no se ejecutó el comando.")
		}
		if len(result.Values) != len(pending.Inputs) {
			return a.fail(ExitVerification, "La respuesta no pasó la verificación; no se ejecutó el comando.")
		}
		if pending.V == protocol.VersionV2 && result.Alg == protocol.AlgES256 && result.Decision == protocol.Approve && cfg.AutoKey != result.AutoKey {
			cfg.AutoKey = result.AutoKey
			if err := config.SaveConfig(cfg); err != nil {
				return a.fail(ExitUnpaired, "No se pudo guardar la configuración local.")
			}
			if result.AutoKey == "" {
				savedAutoKey = nil
			} else if b, err := protocol.UnB64(result.AutoKey); err == nil {
				savedAutoKey = b
			} else {
				savedAutoKey = nil
			}
		}
		if result.Alg == protocol.AlgES256A {
			fmt.Fprintln(a.streams.Err, "Entregado automáticamente por el celular.")
		}
		if result.Alg == protocol.AlgES256 && result.Remember > 0 && a.deps.Agent != nil {
			expires := time.Unix(result.DecidedAt+result.Remember, 0)
			if err := a.deps.Agent.Remember(ctx, cfg.Mailbox, pending.Inputs, result.Values, expires); errors.Is(err, agent.ErrNotRunning) {
				fmt.Fprintln(a.streams.Err, "Aviso: 'csign agente' no está en ejecución; no se recordaron los valores en este PC.")
			} else if err != nil {
				fmt.Fprintln(a.streams.Err, "Aviso: no se pudieron guardar los valores recordados en este PC.")
			}
		}
		if opts.proof {
			cleanup()
			return a.printProof(req, pending, *res)
		}
		return deliver(pending.Inputs, result.Values, cleanup)
	}
}

// approvalProof es lo que necesita otro programa para verificar la aprobación
// sin confiar en csign: los bytes exactos de la solicitud y la respuesta firmada.
type approvalProof struct {
	Request  string            `json:"request"`
	Response protocol.Response `json:"response"`
}

func (a *app) printProof(req protocol.Request, pending *protocol.Pending, res protocol.Response) int {
	req.V, req.ID, req.Inputs, req.EphPub = pending.V, pending.ID, pending.Inputs, ""
	p, err := json.Marshal(req)
	if err != nil {
		return a.fail(ExitVerification, "No se pudo preparar el comprobante.")
	}
	// Se reconstruyen los bytes que firmó el PC; si no son los mismos, el
	// comprobante no serviría.
	h := sha256.Sum256(protocol.LP([]byte("vistobueno/v1/request"), []byte(pending.Mailbox), []byte(pending.ID), p))
	if !bytes.Equal(h[:], pending.Hash) {
		return a.fail(ExitVerification, "No se pudo preparar el comprobante.")
	}
	if err := json.NewEncoder(a.streams.Out).Encode(approvalProof{Request: protocol.B64(p), Response: res}); err != nil {
		return a.fail(ExitVerification, "No se pudo imprimir el comprobante.")
	}
	return ExitOK
}

func allInputsSaved(inputs []protocol.Input) bool {
	if len(inputs) == 0 {
		return false
	}
	for _, in := range inputs {
		if in.Saved == "" {
			return false
		}
	}
	return true
}

// showPendingNotice avisa en el escritorio que hay una solicitud esperando en
// el celular. Solo muestra lo mismo que verá el celular: motivo, comando y
// nombres de campos; nunca valores.
//
// Si todo lo pedido son credenciales guardadas, el celular puede entregarlas
// solo en un par de segundos; entonces el aviso espera NoticeDelay y no se
// muestra si la respuesta llega antes. Las entregas automáticas no avisan en
// el escritorio: basta la línea en la terminal.
func (a *app) showPendingNotice(req protocol.Request, expires int64) func() {
	if a.deps.Notify == nil {
		return func() {}
	}
	notice := pendingNotice(req, expires)
	if a.deps.NoticeDelay <= 0 || !allInputsSaved(req.Inputs) {
		return a.deps.Notify(notice)
	}
	var mu sync.Mutex
	finished := false
	var closeShown func()
	timer := time.AfterFunc(a.deps.NoticeDelay, func() {
		mu.Lock()
		defer mu.Unlock()
		if !finished {
			closeShown = a.deps.Notify(notice)
		}
	})
	return func() {
		timer.Stop()
		mu.Lock()
		finished = true
		c := closeShown
		mu.Unlock()
		if c != nil {
			c()
		}
	}
}

func pendingNotice(req protocol.Request, expires int64) desktop.Notice {
	var b strings.Builder
	b.WriteString(oneLine(req.Reason, 200))
	if len(req.Command) > 0 {
		cmd := append([]string{filepath.Base(req.Command[0])}, req.Command[1:]...)
		b.WriteString("\n$ ")
		b.WriteString(oneLine(strings.Join(cmd, " "), 160))
	}
	if len(req.Inputs) > 0 {
		names := make([]string, len(req.Inputs))
		for i, in := range req.Inputs {
			names[i] = in.Name
		}
		b.WriteString("\nPide: ")
		b.WriteString(oneLine(strings.Join(names, ", "), 120))
	}
	b.WriteString("\nVence a las ")
	b.WriteString(time.Unix(expires, 0).Format("15:04"))
	return desktop.Notice{
		Summary: "Countersign: revisa tu celular",
		Body:    b.String(),
	}
}

// oneLine quita saltos y caracteres de control y recorta a max runas.
func oneLine(s string, max int) string {
	out := make([]rune, 0, len(s))
	for _, r := range s {
		if unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			r = ' '
		}
		out = append(out, r)
		if len(out) >= max {
			out = append(out[:max-1], '…')
			break
		}
	}
	return strings.TrimSpace(string(out))
}
