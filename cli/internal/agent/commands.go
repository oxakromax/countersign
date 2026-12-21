package agent

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"unicode/utf8"
)

const (
	exitOK    = 0
	exitError = 1
	exitUsage = 2
)

var errPromptCanceled = errors.New("cancelado")

func normalizeIO(stdin io.Reader, stdout, stderr io.Writer) (io.Reader, io.Writer, io.Writer) {
	if stdin == nil {
		stdin = strings.NewReader("")
	}
	if stdout == nil {
		stdout = io.Discard
	}
	if stderr == nil {
		stderr = io.Discard
	}
	return stdin, stdout, stderr
}

func commandError(stderr io.Writer, err error) int {
	msg := err.Error()
	if errors.Is(err, ErrUnavailable) {
		msg = "la bóveda está cerrada; desbloquéala con 'csign agente desbloquear'"
	}
	fmt.Fprintf(stderr, "Error: %s\n", msg)
	return exitError
}

func canceledOrError(stderr io.Writer, err error) int {
	if errors.Is(err, errPromptCanceled) || errors.Is(err, context.Canceled) {
		fmt.Fprintln(stderr, "Cancelado.")
		return exitError
	}
	return commandError(stderr, err)
}

func readSecretPrompt(ctx context.Context, in io.Reader, errOut io.Writer, prompt, title string) (string, error) {
	if f, ok := in.(*os.File); ok && isTerminal(f) {
		fmt.Fprint(errOut, prompt)
		b, err := readHiddenTTY(ctx, int(f.Fd()))
		fmt.Fprintln(errOut)
		if err != nil {
			return "", err
		}
		s := string(b)
		zeroBytes(b)
		return s, nil
	}
	out, code, err := runZenity(ctx, "zenity", []string{
		"--password",
		"--title=" + title,
		"--ok-label=Aceptar",
		"--cancel-label=Cancelar",
	})
	if err != nil {
		return "", err
	}
	switch code {
	case 0:
		return strings.TrimRight(string(out), "\r\n"), nil
	case 1, 5:
		return "", errPromptCanceled
	default:
		return "", errors.New("no se pudo pedir el valor con zenity")
	}
}

func readVisiblePrompt(ctx context.Context, in io.Reader, errOut io.Writer, prompt, title, text string) (string, error) {
	if f, ok := in.(*os.File); ok && isTerminal(f) {
		fmt.Fprint(errOut, prompt)
		return readLineTTY(ctx, f)
	}
	out, code, err := runZenity(ctx, "zenity", []string{
		"--entry",
		"--title=" + title,
		"--text=" + escapeZenityMarkup(text),
		"--ok-label=Aceptar",
		"--cancel-label=Cancelar",
	})
	if err != nil {
		return "", err
	}
	switch code {
	case 0:
		return strings.TrimRight(string(out), "\r\n"), nil
	case 1, 5:
		return "", errPromptCanceled
	default:
		return "", errors.New("no se pudo pedir el valor con zenity")
	}
}

// RunAgente implements `csign agente` with injectable streams and returns an exit
// code.
func RunAgente(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	stdin, stdout, stderr = normalizeIO(stdin, stdout, stderr)
	if len(args) == 0 {
		printAgenteHelp(stderr)
		return exitUsage
	}
	switch args[0] {
	case "-h", "--help", "help", "ayuda":
		printAgenteHelp(stdout)
		return exitOK
	case "iniciar":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: 'csign agente iniciar' no acepta argumentos.")
			return exitUsage
		}
		sigCtx, stop := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)
		defer stop()
		if err := Serve(sigCtx, Options{}); err != nil {
			if errors.Is(err, ErrAlreadyRunning) {
				fmt.Fprintln(stderr, "El agente ya está en ejecución.")
				return exitError
			}
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, "Agente detenido.")
		return exitOK
	case "desbloquear":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: 'csign agente desbloquear' no acepta argumentos.")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		pin, err := readSecretPrompt(ctx, stdin, stderr, "PIN de la bóveda: ", "Countersign: PIN de la bóveda")
		if err != nil {
			return canceledOrError(stderr, err)
		}
		if err := c.Unlock(ctx, pin); err != nil {
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, "Bóveda desbloqueada.")
		return exitOK
	case "bloquear":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: 'csign agente bloquear' no acepta argumentos.")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		if err := c.Lock(ctx); err != nil {
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, "Bóveda bloqueada.")
		return exitOK
	case "estado":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: 'csign agente estado' no acepta argumentos.")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		st, err := c.Status(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		boveda := "cerrada"
		if st.VaultOpen {
			boveda = "abierta"
		}
		fmt.Fprintf(stdout, "Agente: en ejecución\nBóveda: %s\nValores recordados: %d\n", boveda, st.Remembered)
		if len(st.Saved) > 0 {
			fmt.Fprintf(stdout, "Nombres guardados recordados: %s\n", strings.Join(st.Saved, ", "))
		}
		if st.Sync != nil {
			fmt.Fprintf(stdout, "Sincronización con el celular: %s\n", syncText(*st.Sync))
		}
		return exitOK
	default:
		fmt.Fprintf(stderr, "Error: subcomando desconocido %q. Usa 'csign agente --help'.\n", args[0])
		return exitUsage
	}
}

func syncText(st SyncStatus) string {
	text := map[string]string{
		"waiting": "falta aceptarla en el celular",
		"syncing": "en curso",
		"error":   "falló; se vuelve a intentar con el próximo cambio",
	}[st.State]
	if text == "" {
		text = "al día"
	}
	if st.Pending > 0 {
		text += fmt.Sprintf(" (%d por enviar)", st.Pending)
	}
	return text
}

func printAgenteHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign agente <subcomando>

Subcomandos:
  iniciar       Corre el agente en primer plano (socket local privado).
  desbloquear   Pide el PIN de la bóveda y la abre en el agente.
  bloquear      Cierra la bóveda y olvida la clave derivada.
  estado        Muestra si la bóveda está abierta y cuántos valores hay recordados.
`)
}

// RunOlvidar removes remembered values, all of them or only one mailbox.
func RunOlvidar(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	_, stdout, stderr = normalizeIO(stdin, stdout, stderr)
	mailbox := ""
	for i := 0; i < len(args); i++ {
		switch {
		case args[i] == "-h" || args[i] == "--help" || args[i] == "ayuda":
			fmt.Fprintln(stdout, "Uso: csign olvidar [--buzon BUZON]")
			return exitOK
		case args[i] == "--buzon":
			if i+1 >= len(args) || args[i+1] == "" || mailbox != "" {
				fmt.Fprintln(stderr, "Error: uso: csign olvidar [--buzon BUZON]")
				return exitUsage
			}
			mailbox = args[i+1]
			i++
		case strings.HasPrefix(args[i], "--buzon="):
			value := strings.TrimPrefix(args[i], "--buzon=")
			if value == "" || mailbox != "" {
				fmt.Fprintln(stderr, "Error: uso: csign olvidar [--buzon BUZON]")
				return exitUsage
			}
			mailbox = value
		default:
			fmt.Fprintln(stderr, "Error: uso: csign olvidar [--buzon BUZON]")
			return exitUsage
		}
	}
	c, err := Dial(ctx)
	if err != nil {
		return commandError(stderr, err)
	}
	if err := c.Forget(ctx, mailbox); err != nil {
		return commandError(stderr, err)
	}
	if mailbox == "" {
		fmt.Fprintln(stdout, "Se olvidaron todos los valores recordados.")
	} else {
		fmt.Fprintf(stdout, "Se olvidaron los valores recordados del buzón %s.\n", mailbox)
	}
	return exitOK
}

// RunBoveda implements `csign boveda`.
func RunBoveda(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	stdin, stdout, stderr = normalizeIO(stdin, stdout, stderr)
	if len(args) == 0 {
		printBovedaHelp(stderr)
		return exitUsage
	}
	switch args[0] {
	case "-h", "--help", "help", "ayuda":
		printBovedaHelp(stdout)
		return exitOK
	case "crear":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: uso: csign boveda crear")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		pin1, err := readSecretPrompt(ctx, stdin, stderr, "Nuevo PIN: ", "Countersign: nuevo PIN")
		if err != nil {
			return canceledOrError(stderr, err)
		}
		pin2, err := readSecretPrompt(ctx, stdin, stderr, "Repite el PIN: ", "Countersign: repite el PIN")
		if err != nil {
			return canceledOrError(stderr, err)
		}
		if pin1 != pin2 {
			fmt.Fprintln(stderr, "Error: los PIN no coinciden.")
			return exitError
		}
		if err := validatePIN(pin1); err != nil {
			return commandError(stderr, err)
		}
		if err := c.CreateVault(ctx, pin1); err != nil {
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, "Bóveda creada. Desbloquéala con: csign agente desbloquear")
		return exitOK
	case "agregar":
		return runBovedaAgregar(ctx, args[1:], stdin, stdout, stderr)
	case "quitar":
		names := args[1:]
		if len(names) == 0 {
			fmt.Fprintln(stderr, "Error: uso: csign boveda quitar NOMBRE...")
			return exitUsage
		}
		for _, name := range names {
			if !savedNameRE.MatchString(name) {
				fmt.Fprintln(stderr, "Error: los nombres deben usar minúsculas, dígitos, punto, guion o guion bajo.")
				return exitUsage
			}
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		if err := c.RemoveVaultEntries(ctx, names); err != nil {
			return commandError(stderr, err)
		}
		if len(names) == 1 {
			fmt.Fprintln(stdout, "Valor eliminado de la bóveda. También se borra en el celular si lo tenía.")
		} else {
			fmt.Fprintf(stdout, "%d valores eliminados de la bóveda. También se borran en el celular si los tenía.\n", len(names))
		}
		return exitOK
	case "sincronizar":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: uso: csign boveda sincronizar")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		st, err := c.Status(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		if !st.Paired {
			fmt.Fprintln(stderr, "Error: este PC no está emparejado con un celular.")
			return exitError
		}
		if err := c.Sync(ctx); err != nil {
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, "Sincronizando con el celular. Mira el resultado con: csign agente estado")
		return exitOK
	case "listar":
		if len(args) != 1 {
			fmt.Fprintln(stderr, "Error: uso: csign boveda listar")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		entries, err := c.ListVault(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		if len(entries) == 0 {
			fmt.Fprintln(stdout, "La bóveda está vacía.")
			return exitOK
		}
		for _, e := range entries {
			tipo := "secreto"
			if e.Type == typeText {
				tipo = "texto"
			}
			switch e.Sync {
			case syncSent:
				tipo += ", en el celular"
			case syncSkip:
				tipo += ", no se puede sincronizar"
			}
			fmt.Fprintf(stdout, "%s (%s)\n", e.Name, tipo)
		}
		return exitOK
	default:
		fmt.Fprintf(stderr, "Error: subcomando desconocido %q. Usa 'csign boveda --help'.\n", args[0])
		return exitUsage
	}
}

func runBovedaAgregar(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	name := ""
	typ := typeSecret
	fromStdin := false
	for _, arg := range args {
		switch {
		case arg == "--texto":
			typ = typeText
		case arg == "--stdin":
			fromStdin = true
		case arg == "-h" || arg == "--help":
			fmt.Fprintln(stdout, bovedaAgregarUso)
			return exitOK
		case strings.HasPrefix(arg, "-"):
			fmt.Fprintln(stderr, "Error: uso: "+bovedaAgregarUso[len("Uso: "):])
			return exitUsage
		default:
			if name != "" {
				fmt.Fprintln(stderr, "Error: uso: "+bovedaAgregarUso[len("Uso: "):])
				return exitUsage
			}
			name = arg
		}
	}
	if name == "" || !savedNameRE.MatchString(name) {
		fmt.Fprintln(stderr, "Error: uso: "+bovedaAgregarUso[len("Uso: "):])
		return exitUsage
	}
	c, err := Dial(ctx)
	if err != nil {
		return commandError(stderr, err)
	}
	var value string
	if fromStdin {
		value, err = readValueStdin(stdin)
		if err != nil {
			fmt.Fprintln(stderr, "Error:", err)
			return exitUsage
		}
	} else if typ == typeText {
		value, err = readVisiblePrompt(ctx, stdin, stderr, "Valor: ", "Countersign: valor para "+name, "Escribe el valor para "+name)
	} else {
		value, err = readSecretPrompt(ctx, stdin, stderr, "Valor: ", "Countersign: valor para "+name)
	}
	if err != nil {
		return canceledOrError(stderr, err)
	}
	if err := c.AddVaultEntry(ctx, name, typ, value); err != nil {
		return commandError(stderr, err)
	}
	fmt.Fprintln(stdout, "Valor guardado en la bóveda.")
	return exitOK
}

const bovedaAgregarUso = "Uso: csign boveda agregar NOMBRE [--texto] [--stdin]"

// maxStdinValue bounds a value read with --stdin so it fits the agent's
// one-line request even after JSON escaping.
const maxStdinValue = 2048

// readValueStdin reads a value piped on stdin, dropping one trailing newline
// (as `echo` or `printf '%s\n'` add). It refuses a terminal so the value is
// never typed with echo, and refuses empty, oversized, NUL or invalid UTF-8.
func readValueStdin(in io.Reader) (string, error) {
	if f, ok := in.(*os.File); ok && isTerminal(f) {
		return "", errors.New("--stdin necesita el valor por una tubería; sin --stdin se pide sin eco")
	}
	buf, err := io.ReadAll(io.LimitReader(in, maxStdinValue+3))
	defer zeroBytes(buf)
	if err != nil {
		return "", errors.New("no se pudo leer la entrada estándar")
	}
	b := buf
	if n := len(b); n > 0 && b[n-1] == '\n' {
		b = b[:n-1]
		if n := len(b); n > 0 && b[n-1] == '\r' {
			b = b[:n-1]
		}
	}
	switch {
	case len(b) == 0:
		return "", errors.New("la entrada estándar llegó vacía")
	case len(b) > maxStdinValue:
		return "", fmt.Errorf("el valor supera %d bytes", maxStdinValue)
	case bytes.IndexByte(b, 0) >= 0 || !utf8.Valid(b):
		return "", errors.New("el valor debe ser texto UTF-8 sin NUL")
	}
	return string(b), nil
}

func printBovedaHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign boveda <subcomando>

Subcomandos:
  crear                      Crea la bóveda cifrada con un PIN (se pide dos veces).
  agregar NOMBRE [--texto] [--stdin]
                             Agrega un valor secreto (o de texto con --texto).
                             Con --stdin lo lee de una tubería, para scripts y
                             agentes: echo "$TOKEN" | csign boveda agregar n --stdin
  quitar NOMBRE...           Quita valores de la bóveda, también en el celular.
  sincronizar                Intercambia ahora los cambios con el celular.
  listar                     Lista solo los nombres y el tipo de cada valor.

Con la bóveda abierta, los valores se copian cifrados al celular emparejado, que
los guarda sellados sin pedir huella; se abren con la huella la primera vez que
se usan. Del celular solo llegan los que la persona elige.

Los valores y el PIN se piden por la terminal sin eco o con zenity, o se leen de
una tubería con --stdin; nunca se muestran por pantalla ni se pasan como
argumentos de línea de comandos.
`)
}
