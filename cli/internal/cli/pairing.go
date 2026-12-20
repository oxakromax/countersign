package cli

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
	"unicode"

	"github.com/mdp/qrterminal/v3"
	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/sigwatch"
	"github.com/oxakromax/countersign/cli/internal/worker"
	"golang.org/x/term"
)

type pairPayload struct {
	V int    `json:"v"`
	U string `json:"u"`
	M string `json:"m"`
	K string `json:"k"`
	C string `json:"c"`
}

func pairingURI(workerURL, mailbox string, secret, commit []byte) (string, error) {
	p := pairPayload{
		V: 1,
		U: workerURL,
		M: mailbox,
		K: protocol.B64(secret),
		C: protocol.B64(commit),
	}
	raw, err := json.Marshal(p)
	if err != nil {
		return "", err
	}
	return "countersign://pair?d=" + protocol.B64(raw), nil
}

func randomBytes(n int) ([]byte, error) {
	b := make([]byte, n)
	if _, err := io.ReadFull(rand.Reader, b); err != nil {
		return nil, err
	}
	return b, nil
}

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
	if strings.TrimSpace(url) == "" {
		return "", false, errors.New("falta --url URL")
	}
	return url, false, nil
}

func (a *app) printPairHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign emparejar --url URL

Crea un buzón en el Worker, muestra el QR y espera la oferta del celular.
El token de inscripción se lee de la variable CSIGN_ENROLL_TOKEN o se pide de forma
oculta en la terminal. Después de publicar la revelación, pide escribir el código
de 6 dígitos que muestra el celular (nunca muestra el del PC). Tras 3 códigos
equivocados borra el buzón. Si se rechaza, falla o se interrumpe, también borra
el buzón y el QR de la pantalla.
`)
}

func adaptDeviceName(name string) string {
	var b strings.Builder
	count := 0
	for _, r := range name {
		if !unicode.IsPrint(r) {
			continue
		}
		if count >= 64 {
			break
		}
		b.WriteRune(r)
		count++
	}
	out := strings.TrimSpace(b.String())
	if out == "" || !protocol.ValidDeviceName(out) {
		return "PC"
	}
	return out
}

func safeDeviceName(name string) string {
	if protocol.ValidDeviceName(name) {
		return name
	}
	return "(nombre inválido)"
}

func normalizeCode(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return r
	}, s)
}

func codeMatches(input, sas string) bool {
	inHash := sha256.Sum256([]byte(normalizeCode(input)))
	sasHash := sha256.Sum256([]byte(sas))
	return subtle.ConstantTimeCompare(inHash[:], sasHash[:]) == 1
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
	fmt.Fprintln(d.out, "Escanea este código QR con la app countersign:")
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

func (a *app) runPair(args []string) int {
	rawURL, help, err := parsePairArgs(args)
	if help {
		a.printPairHelp(a.streams.Out)
		return ExitOK
	}
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	normalizedURL, err := worker.NormalizeURL(rawURL)
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	if _, err := config.LoadConfig(); err == nil {
		return a.fail(ExitUsage, "Ya hay un emparejamiento; usa 'csign desemparejar' antes de volver a emparejar.")
	} else if !errors.Is(err, config.ErrNotPaired) {
		return a.fail(ExitUsage, "Ya hay una configuración de emparejamiento; usa 'csign desemparejar'.")
	}
	if !a.streams.Terminal.Interactive() {
		return a.fail(ExitUsage, "emparejar requiere una terminal interactiva para confirmar el emparejamiento.")
	}
	if err := config.CheckKeyring(); err != nil {
		return a.fail(ExitUnpaired, "El llavero no está disponible; no se puede emparejar sin él.")
	}

	ctx, cancel := context.WithCancel(context.Background())
	watcher := sigwatch.New(cancel)
	defer watcher.Stop()
	defer cancel()

	token := strings.TrimSpace(a.deps.Getenv("CSIGN_ENROLL_TOKEN"))
	if token == "" {
		b, err := a.streams.Terminal.ReadPassword(ctx, "Token de inscripción: ")
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if err != nil {
			return a.fail(ExitUsage, "No se pudo leer el token de inscripción de forma oculta.")
		}
		token = strings.TrimSpace(string(b))
		clear(b)
	}
	if sig := watcher.Pending(); sig != nil {
		return sigwatch.ExitCodeForSignal(sig)
	}
	if token == "" {
		return a.fail(ExitUsage, "Falta el token de inscripción (CSIGN_ENROLL_TOKEN o terminal).")
	}
	client, err := workerClient(normalizedURL, a.deps)
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	defer client.CloseIdleConnections()

	mailbox := protocol.NewID()
	pcPub, pcPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudo generar la clave del PC.")
	}
	defer clear(pcPriv)
	pcTokenBytes, err := randomBytes(32)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudo generar el token del PC.")
	}
	pcToken := protocol.B64(pcTokenBytes)
	clear(pcTokenBytes)
	rawHost, _ := a.deps.Hostname()
	pcName := adaptDeviceName(rawHost)

	pcPair, err := protocol.NewPCPairing(mailbox, pcPub, pcName)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudo preparar el emparejamiento.")
	}
	defer clear(pcPair.Secret())
	_, pairToken, err := protocol.DerivePairKeys(pcPair.Secret(), mailbox)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudieron derivar las claves de emparejamiento.")
	}

	mailboxCreated := false
	cleanup := func() {
		if !mailboxCreated {
			return
		}
		mailboxCreated = false
		delCtx, delCancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer delCancel()
		if err := client.DeleteMailbox(delCtx, pcToken, mailbox); err != nil {
			fmt.Fprintln(a.streams.Err, "Aviso: no se pudo borrar el buzón en el Worker.")
		}
	}
	defer cleanup()
	pairingExpiresAt, err := client.CreateMailbox(ctx, token, mailbox, protocol.TokenHash(pcToken), protocol.TokenHash(pairToken))
	if err != nil {
		var apiErr *worker.APIError
		if !errors.As(err, &apiErr) || watcher.Pending() != nil {
			mailboxCreated = true
		}
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if errors.As(err, &apiErr) && apiErr.Status == http.StatusUnauthorized {
			return a.fail(ExitNetwork, "El Worker rechazó el token de inscripción.")
		}
		return a.fail(ExitNetwork, "No se pudo crear el buzón en el Worker.")
	}
	mailboxCreated = true
	if sig := watcher.Pending(); sig != nil {
		return sigwatch.ExitCodeForSignal(sig)
	}

	deadline := a.deps.Now().Add(5 * time.Minute)
	if pairingExpiresAt > 0 {
		serverDeadline := time.Unix(pairingExpiresAt, 0)
		if serverDeadline.Before(deadline) {
			deadline = serverDeadline
		}
	}
	uri, err := pairingURI(normalizedURL, mailbox, pcPair.Secret(), pcPair.Commit())
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudo construir el código QR.")
	}
	display := &qrDisplay{out: a.streams.Out, terminal: outputIsTerminal(a.streams.Out), onQR: a.deps.OnQR}
	display.Show(uri)
	defer display.Clear()
	fail := func(code int, format string, args ...any) int {
		display.Clear()
		return a.fail(code, format, args...)
	}

	var paired protocol.Paired
	phoneName := ""
	phoneSPKI := ""
	for {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if !a.deps.Now().Before(deadline) {
			return fail(ExitExpired, "El emparejamiento venció.")
		}
		offer, pending, err := client.GetPairing(ctx, pcToken, mailbox)
		if err != nil {
			if sig := watcher.Pending(); sig != nil {
				return sigwatch.ExitCodeForSignal(sig)
			}
			var apiErr *worker.APIError
			if errors.As(err, &apiErr) {
				if apiErr.Status == http.StatusGone {
					return fail(ExitExpired, "El emparejamiento venció.")
				}
				if apiErr.Status == http.StatusUnauthorized {
					return fail(ExitNetwork, "El Worker rechazó el token del buzón.")
				}
				if apiErr.Status == http.StatusTooManyRequests {
					wait := apiErr.RetryAfter
					if wait <= 0 {
						wait = a.deps.PollInterval
					}
					remaining := deadline.Sub(a.deps.Now())
					if remaining <= 0 {
						return fail(ExitExpired, "El emparejamiento venció.")
					}
					if wait > remaining {
						wait = remaining
					}
					if err := a.sleep(ctx, wait); err != nil {
						if sig := watcher.Pending(); sig != nil {
							return sigwatch.ExitCodeForSignal(sig)
						}
						return fail(ExitNetwork, "No se pudo esperar el emparejamiento.")
					}
					continue
				}
				return fail(ExitNetwork, "El Worker respondió con un error al consultar el emparejamiento.")
			}
			if errors.Is(err, worker.ErrBadPayload) {
				return fail(ExitVerification, "El emparejamiento recibido no se pudo verificar.")
			}
			return fail(ExitNetwork, "No se pudo consultar el emparejamiento en el Worker.")
		}
		if pending {
			if err := a.sleep(ctx, a.deps.PollInterval); err != nil {
				if sig := watcher.Pending(); sig != nil {
					return sigwatch.ExitCodeForSignal(sig)
				}
				return fail(ExitNetwork, "No se pudo esperar el emparejamiento.")
			}
			continue
		}
		p, err := pcPair.Accept(*offer)
		if err != nil {
			return fail(ExitVerification, "La oferta de emparejamiento no pasó la verificación; se borró el buzón.")
		}
		paired = p
		phoneName = offer.Name
		phoneSPKI = offer.SPKI
		clear(pcPair.Secret())
		break
	}

	reveal, err := pcPair.Reveal()
	if err != nil {
		return fail(ExitVerification, "No se pudo publicar la revelación del emparejamiento.")
	}
	if err := client.RevealPairing(ctx, pcToken, mailbox, reveal); err != nil {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		var apiErr *worker.APIError
		if errors.As(err, &apiErr) {
			if apiErr.Status == http.StatusGone {
				return fail(ExitExpired, "El emparejamiento venció.")
			}
			if apiErr.Status == http.StatusUnauthorized {
				return fail(ExitNetwork, "El Worker rechazó el token del buzón.")
			}
		}
		return fail(ExitNetwork, "No se pudo publicar la revelación en el Worker.")
	}
	display.Clear()

	keys, err := protocol.DeriveKeys(paired.Root, mailbox)
	if err != nil {
		return fail(ExitVerification, "No se pudieron derivar las claves de emparejamiento.")
	}
	defer clear(keys.Meta)
	defer clear(keys.Mac)
	phoneTokenHash := protocol.TokenHash(keys.PhoneToken)
	defer clear(paired.Root)

	fmt.Fprintf(a.streams.Out, "Celular: %s\n", safeDeviceName(phoneName))
	matched := false
	for attempt := 1; attempt <= 3; attempt++ {
		prompt := fmt.Sprintf("Escribe el código de 6 dígitos que muestra tu celular (intento %d de 3): ", attempt)
		line, err := a.streams.Terminal.ReadLine(ctx, prompt)
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if err != nil {
			return fail(ExitDenied, "Emparejamiento cancelado; se borró el buzón.")
		}
		if codeMatches(line, paired.SAS) {
			matched = true
			break
		}
		if attempt < 3 {
			fmt.Fprintln(a.streams.Err, "Código incorrecto.")
		}
	}
	if !matched {
		return fail(ExitDenied, "Código incorrecto tres veces; se borró el buzón.")
	}
	if err := client.ConfirmPairing(ctx, pcToken, mailbox, phoneTokenHash); err != nil {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		var apiErr *worker.APIError
		if errors.As(err, &apiErr) && apiErr.Status == http.StatusGone {
			return fail(ExitExpired, "El emparejamiento venció.")
		}
		return fail(ExitNetwork, "No se pudo confirmar el emparejamiento en el Worker.")
	}
	if sig := watcher.Pending(); sig != nil {
		return sigwatch.ExitCodeForSignal(sig)
	}
	spkiBytes, err := protocol.UnB64(phoneSPKI)
	if err != nil {
		return fail(ExitVerification, "La clave pública del celular no es válida.")
	}
	cfg := config.Config{
		Version:   1,
		URL:       normalizedURL,
		Mailbox:   mailbox,
		PCPub:     protocol.B64(pcPub),
		PCName:    pcName,
		PhoneName: phoneName,
		PhoneSPKI: protocol.B64(spkiBytes),
	}
	if err := config.SaveSecrets(paired.Root, pcPriv.Seed(), pcToken); err != nil {
		return fail(mapConfigErr(err), "No se pudieron guardar los secretos en el llavero.")
	}
	if err := config.SaveConfig(cfg); err != nil {
		_ = config.DeleteSecrets()
		return fail(ExitUnpaired, "No se pudo guardar la configuración local.")
	}
	mailboxCreated = false
	fmt.Fprintf(a.streams.Out, "Emparejado con %s.\n", safeDeviceName(phoneName))
	return ExitOK
}
