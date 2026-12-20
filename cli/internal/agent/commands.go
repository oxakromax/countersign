package agent

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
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
		return exitOK
	default:
		fmt.Fprintf(stderr, "Error: subcomando desconocido %q. Usa 'csign agente --help'.\n", args[0])
		return exitUsage
	}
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
		if len(args) != 2 {
			fmt.Fprintln(stderr, "Error: uso: csign boveda quitar NOMBRE")
			return exitUsage
		}
		name := args[1]
		if !savedNameRE.MatchString(name) {
			fmt.Fprintln(stderr, "Error: el nombre debe usar minúsculas, dígitos, punto, guion o guion bajo.")
			return exitUsage
		}
		c, err := Dial(ctx)
		if err != nil {
			return commandError(stderr, err)
		}
		if err := c.RemoveVaultEntry(ctx, name); err != nil {
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, "Valor eliminado de la bóveda.")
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
	for _, arg := range args {
		switch {
		case arg == "--texto":
			typ = typeText
		case arg == "-h" || arg == "--help":
			fmt.Fprintln(stdout, "Uso: csign boveda agregar NOMBRE [--texto]")
			return exitOK
		case strings.HasPrefix(arg, "-"):
			fmt.Fprintln(stderr, "Error: uso: csign boveda agregar NOMBRE [--texto]")
			return exitUsage
		default:
			if name != "" {
				fmt.Fprintln(stderr, "Error: uso: csign boveda agregar NOMBRE [--texto]")
				return exitUsage
			}
			name = arg
		}
	}
	if name == "" || !savedNameRE.MatchString(name) {
		fmt.Fprintln(stderr, "Error: uso: csign boveda agregar NOMBRE [--texto]")
		return exitUsage
	}
	c, err := Dial(ctx)
	if err != nil {
		return commandError(stderr, err)
	}
	var value string
	if typ == typeText {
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

func printBovedaHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign boveda <subcomando>

Subcomandos:
  crear                      Crea la bóveda cifrada con un PIN (se pide dos veces).
  agregar NOMBRE [--texto]   Agrega un valor secreto (o de texto con --texto).
  quitar NOMBRE              Quita un valor de la bóveda.
  listar                     Lista solo los nombres y el tipo de cada valor.

Los valores y el PIN se piden por la terminal sin eco o con zenity; nunca se
muestran por pantalla ni se pasan como argumentos de línea de comandos.
`)
}
