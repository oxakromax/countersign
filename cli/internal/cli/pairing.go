package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/mdp/qrterminal/v3"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/sigwatch"
	"github.com/oxakromax/countersign/cli/internal/worker"
	"golang.org/x/term"
)

func parsePairArgs(args []string) (url string, help bool, err error) {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case arg == "--help" || arg == "-h":
			return "", true, nil
		case arg == "--url":
			if i+1 >= len(args) {
				return "", false, errors.New("falta el valor de --url")
			}
			i++
			url = args[i]
		case strings.HasPrefix(arg, "--url="):
			url = strings.TrimPrefix(arg, "--url=")
		default:
			return "", false, errors.New("opción desconocida para emparejar")
		}
	}
	return url, false, nil
}

func (a *app) printPairHelp(w io.Writer) {
	fmt.Fprintf(w, `Uso: csign emparejar [--url URL]

Crea un buzón en el Worker, muestra el QR y espera la oferta del celular.
Sin --url usa %s; indícala solo si tienes tu propio Worker.
No hace falta cuenta ni registro. Después de publicar la revelación, pide
escribir el código de 6 dígitos que muestra el celular (nunca muestra el del
PC). Tras 3 códigos equivocados borra el buzón. Si se rechaza, falla o se
interrumpe, también borra el buzón y el QR de la pantalla.
`, a.deps.DefaultURL)
}

func outputIsTerminal(w io.Writer) bool {
	f, ok := w.(*os.File)
	if !ok {
		return false
	}
	return term.IsTerminal(int(f.Fd()))
}

type qrDisplay struct {
	out      io.Writer
	terminal bool
	active   bool
	onQR     func(string)
}

func (d *qrDisplay) Show(uri string) {
	if d.terminal {
		fmt.Fprint(d.out, "\x1b[?1049h\x1b[2J\x1b[H")
		d.active = true
	}
	fmt.Fprintln(d.out, "Escanea este código QR con la app Countersign:")
	qrterminal.GenerateWithConfig(uri, qrterminal.Config{
		Level:     qrterminal.L,
		Writer:    d.out,
		BlackChar: qrterminal.BLACK,
		WhiteChar: qrterminal.WHITE,
		QuietZone: 2,
	})
	fmt.Fprintln(d.out)
	if d.onQR != nil {
		d.onQR(uri)
	}
}

func (d *qrDisplay) Clear() {
	if d.active {
		fmt.Fprint(d.out, "\x1b[?1049l")
		d.active = false
	}
}

func pairExitCode(err error) int {
	var pe *pairing.Error
	if !errors.As(err, &pe) {
		return ExitUnpaired
	}
	switch pe.Kind {
	case pairing.KindPaired:
		return ExitUsage
	case pairing.KindNetwork, pairing.KindBusy:
		return ExitNetwork
	case pairing.KindExpired:
		return ExitExpired
	case pairing.KindVerification:
		return ExitVerification
	case pairing.KindDenied:
		return ExitDenied
	default:
		return ExitUnpaired
	}
}

func (a *app) runPair(args []string) int {
	rawURL, help, err := parsePairArgs(args)
	if help {
		a.printPairHelp(a.streams.Out)
		return ExitOK
	}
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	if strings.TrimSpace(rawURL) == "" {
		rawURL = a.deps.DefaultURL
	}
	if rawURL == "" {
		return a.fail(ExitUsage, "falta --url URL")
	}
	normalizedURL, err := worker.NormalizeURL(rawURL)
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	if !a.streams.Terminal.Interactive() {
		return a.fail(ExitUsage, "emparejar requiere una terminal interactiva para confirmar el emparejamiento.")
	}
	ctx, cancel := context.WithCancel(context.Background())
	watcher := sigwatch.New(cancel)
	defer watcher.Stop()
	defer cancel()
	if err := pairing.CheckAvailable(ctx); err != nil {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		return a.fail(pairExitCode(err), "%s", err.Error())
	}

	client, err := workerClient(normalizedURL, a.deps)
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	defer client.CloseIdleConnections()

	display := &qrDisplay{out: a.streams.Out, terminal: outputIsTerminal(a.streams.Out), onQR: a.deps.OnQR}
	defer display.Clear()
	// A signal cancels ctx, which makes the step in progress fail: the signal
	// decides the exit code then, not that failure.
	fail := func(err error) int {
		display.Clear()
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		return a.fail(pairExitCode(err), "%s", err.Error())
	}

	host, _ := a.deps.Hostname()
	session, err := pairing.Start(ctx, pairing.Options{
		URL:          normalizedURL,
		Client:       client,
		Hostname:     host,
		Now:          a.deps.Now,
		PollInterval: a.deps.PollInterval,
	})
	if err != nil {
		return fail(err)
	}
	defer func() {
		if err := session.Close(); err != nil {
			fmt.Fprintln(a.streams.Err, "Aviso: no se pudo borrar el buzón en el Worker.")
		}
	}()
	if sig := watcher.Pending(); sig != nil {
		return sigwatch.ExitCodeForSignal(sig)
	}
	display.Show(session.URI())
	if err := session.WaitPhone(ctx); err != nil {
		return fail(err)
	}
	display.Clear()

	fmt.Fprintf(a.streams.Out, "Celular: %s\n", session.PhoneName())
	for attempt := 1; ; attempt++ {
		prompt := fmt.Sprintf("Escribe el código de 6 dígitos que muestra tu celular (intento %d de %d): ", attempt, pairing.MaxCodeAttempts)
		line, err := a.streams.Terminal.ReadLine(ctx, prompt)
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if err != nil {
			return a.fail(ExitDenied, "Emparejamiento cancelado; se borró el buzón.")
		}
		matched, _, err := session.CheckCode(line)
		if err != nil {
			return fail(err)
		}
		if matched {
			break
		}
		fmt.Fprintln(a.streams.Err, "Código incorrecto.")
	}
	if err := session.Finish(ctx); err != nil {
		return fail(err)
	}
	a.pairingChanged()
	fmt.Fprintf(a.streams.Out, "Emparejado con %s.\n", session.PhoneName())
	return ExitOK
}

// pairingChanged tells the local agent, if any, that this PC was paired or
// unpaired: it forgets remembered values and refreshes the desktop app.
func (a *app) pairingChanged() {
	if a.deps.PairingChanged != nil {
		a.deps.PairingChanged()
	}
}
