package cli

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/mdp/qrterminal/v3"
	"github.com/oxakromax/vistobueno/cli/internal/config"
	"github.com/oxakromax/vistobueno/cli/internal/protocol"
	"github.com/oxakromax/vistobueno/cli/internal/sigwatch"
	"github.com/oxakromax/vistobueno/cli/internal/worker"
)

type pairPayload struct {
	V int    `json:"v"`
	U string `json:"u"`
	M string `json:"m"`
	K string `json:"k"`
	P string `json:"p"`
	N string `json:"n"`
}

func pairingURI(workerURL, mailbox string, pairSecret []byte, pcPub ed25519.PublicKey, name string) (string, error) {
	p := pairPayload{
		V: 1,
		U: workerURL,
		M: mailbox,
		K: protocol.B64(pairSecret),
		P: protocol.B64(pcPub),
		N: name,
	}
	raw, err := json.Marshal(p)
	if err != nil {
		return "", err
	}
	return "vistobueno://pair?d=" + protocol.B64(raw), nil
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
	fmt.Fprint(w, `Uso: vb emparejar --url URL

Crea un buzón en el Worker, muestra el QR y espera a que el celular se empareje.
El token de inscripción se lee de la variable VB_ENROLL_TOKEN o se pide de forma
oculta en la terminal. Requiere una terminal interactiva para confirmar el código
de 6 dígitos. Si se rechaza, falla o se interrumpe, se borra el buzón.
`)
}

func isConfirm(s string) bool {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "si", "sí", "s", "y", "yes":
		return true
	}
	return false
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
		return a.fail(ExitUsage, "Ya hay un emparejamiento; usa 'vb desemparejar' antes de volver a emparejar.")
	} else if !errors.Is(err, config.ErrNotPaired) {
		return a.fail(ExitUsage, "Ya hay una configuración de emparejamiento; usa 'vb desemparejar'.")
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

	token := strings.TrimSpace(a.deps.Getenv("VB_ENROLL_TOKEN"))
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
		return a.fail(ExitUsage, "Falta el token de inscripción (VB_ENROLL_TOKEN o terminal).")
	}
	client, err := workerClient(normalizedURL, a.deps)
	if err != nil {
		return a.fail(ExitUsage, "%s", err.Error())
	}
	defer client.CloseIdleConnections()

	mailbox := protocol.NewID()
	pairSecret, err := randomBytes(32)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudo generar el secreto de emparejamiento.")
	}
	defer clear(pairSecret)
	keys, err := protocol.DeriveKeys(pairSecret, mailbox)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudieron derivar las claves de emparejamiento.")
	}
	defer clear(keys.Meta)
	defer clear(keys.Mac)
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
	pcName, err := hostname()
	if err != nil {
		pcName = "PC"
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
	pairingExpiresAt, err := client.CreateMailbox(ctx, token, mailbox, protocol.TokenHash(pcToken), protocol.TokenHash(keys.PhoneToken))
	if err != nil {
		var apiErr *worker.APIError
		if !errors.As(err, &apiErr) || watcher.Pending() != nil {
			// La petición pudo haber llegado al Worker; intentamos borrar el buzón.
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
	uri, err := pairingURI(normalizedURL, mailbox, pairSecret, pcPub, pcName)
	if err != nil {
		return a.fail(ExitUnpaired, "No se pudo construir el código QR.")
	}
	fmt.Fprintln(a.streams.Out, "Escanea este código QR con la app vistobueno:")
	qrterminal.GenerateWithConfig(uri, qrterminal.Config{
		Level:     qrterminal.L,
		Writer:    a.streams.Out,
		BlackChar: qrterminal.BLACK,
		WhiteChar: qrterminal.WHITE,
		QuietZone: 2,
	})
	fmt.Fprintln(a.streams.Out)
	if a.deps.OnQR != nil {
		a.deps.OnQR(uri)
	}

	for {
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if !a.deps.Now().Before(deadline) {
			return a.fail(ExitExpired, "El emparejamiento venció.")
		}
		p, pending, err := client.GetPairing(ctx, pcToken, mailbox)
		if err != nil {
			if sig := watcher.Pending(); sig != nil {
				return sigwatch.ExitCodeForSignal(sig)
			}
			var apiErr *worker.APIError
			if errors.As(err, &apiErr) {
				if apiErr.Status == http.StatusGone {
					return a.fail(ExitExpired, "El emparejamiento venció.")
				}
				if apiErr.Status == http.StatusUnauthorized {
					return a.fail(ExitNetwork, "El Worker rechazó el token del buzón.")
				}
				if apiErr.Status == http.StatusTooManyRequests {
					wait := apiErr.RetryAfter
					if wait <= 0 {
						wait = a.deps.PollInterval
					}
					remaining := deadline.Sub(a.deps.Now())
					if remaining <= 0 {
						return a.fail(ExitExpired, "El emparejamiento venció.")
					}
					if wait > remaining {
						wait = remaining
					}
					if err := a.sleep(ctx, wait); err != nil {
						if sig := watcher.Pending(); sig != nil {
							return sigwatch.ExitCodeForSignal(sig)
						}
						return a.fail(ExitNetwork, "No se pudo esperar el emparejamiento.")
					}
					continue
				}
				return a.fail(ExitNetwork, "El Worker respondió con un error al consultar el emparejamiento.")
			}
			if errors.Is(err, worker.ErrBadPayload) {
				return a.fail(ExitVerification, "El emparejamiento recibido no se pudo verificar.")
			}
			return a.fail(ExitNetwork, "No se pudo consultar el emparejamiento en el Worker.")
		}
		if pending {
			if err := a.sleep(ctx, a.deps.PollInterval); err != nil {
				if sig := watcher.Pending(); sig != nil {
					return sigwatch.ExitCodeForSignal(sig)
				}
				return a.fail(ExitNetwork, "No se pudo esperar el emparejamiento.")
			}
			continue
		}
		spki, err1 := protocol.UnB64(p.SPKI)
		mac, err2 := protocol.UnB64(p.MAC)
		if err1 != nil || err2 != nil || protocol.VerifyPairing(keys.Mac, mailbox, spki, p.Name, mac) != nil {
			return a.fail(ExitVerification, "El emparejamiento no pasó la verificación; no se guardó nada.")
		}
		code := protocol.SAS(mailbox, pcPub, spki)
		fmt.Fprintf(a.streams.Out, "Celular: %s\nCódigo de verificación: %s\n", p.Name, code)
		line, err := a.streams.Terminal.ReadLine(ctx, "Si coincide con tu celular, escribe 'si' para confirmar: ")
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		if err != nil || !isConfirm(line) {
			return a.fail(ExitDenied, "Emparejamiento rechazado; se borró el buzón.")
		}
		if err := client.ConfirmPairing(ctx, pcToken, mailbox); err != nil {
			if sig := watcher.Pending(); sig != nil {
				return sigwatch.ExitCodeForSignal(sig)
			}
			return a.fail(ExitNetwork, "No se pudo confirmar el emparejamiento en el Worker.")
		}
		if sig := watcher.Pending(); sig != nil {
			return sigwatch.ExitCodeForSignal(sig)
		}
		cfg := config.Config{
			Version:   1,
			URL:       normalizedURL,
			Mailbox:   mailbox,
			PCPub:     protocol.B64(pcPub),
			PCName:    pcName,
			PhoneName: p.Name,
			PhoneSPKI: protocol.B64(spki),
		}
		if err := config.SaveSecrets(pairSecret, pcPriv.Seed(), pcToken); err != nil {
			return a.fail(mapConfigErr(err), "No se pudieron guardar los secretos en el llavero.")
		}
		if err := config.SaveConfig(cfg); err != nil {
			_ = config.DeleteSecrets()
			return a.fail(ExitUnpaired, "No se pudo guardar la configuración local.")
		}
		mailboxCreated = false
		fmt.Fprintf(a.streams.Out, "Emparejado con %s.\n", p.Name)
		return ExitOK
	}
}

func hostname() (string, error) {
	h, err := os.Hostname()
	if err != nil {
		return "", err
	}
	h = strings.TrimSpace(h)
	if h == "" {
		return "", errors.New("nombre de host vacío")
	}
	return h, nil
}
