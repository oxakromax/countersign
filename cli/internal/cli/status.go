package cli

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

func (a *app) runStatus(args []string) int {
	for _, arg := range args {
		if arg == "--help" || arg == "-h" {
			fmt.Fprint(a.streams.Out, "Uso: csign estado\n\nMuestra el estado del emparejamiento local.\n")
			return ExitOK
		}
	}
	if len(args) > 0 {
		return a.fail(ExitUsage, "estado no acepta argumentos")
	}
	cfg, err := config.LoadConfig()
	if err != nil {
		if errors.Is(err, config.ErrNotPaired) {
			fmt.Fprintln(a.streams.Out, "Sin emparejar.")
			return ExitUnpaired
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
		return a.fail(ExitUnpaired, "Sin emparejar.")
	}
	defer clear(ident.Root)
	defer clear([]byte(ident.PCSig))
	fmt.Fprintln(a.streams.Out, "Estado: emparejado")
	fmt.Fprintf(a.streams.Out, "Worker: %s\n", cfg.URL)
	fmt.Fprintf(a.streams.Out, "Buzón: %s\n", cfg.Mailbox)
	if cfg.PCName != "" {
		fmt.Fprintf(a.streams.Out, "PC: %s\n", pairing.SafeDeviceName(cfg.PCName))
	}
	fmt.Fprintf(a.streams.Out, "Celular: %s\n", pairing.SafeDeviceName(cfg.PhoneName))
	return ExitOK
}

func (a *app) runUnpair(args []string) int {
	soloLocal := false
	for _, arg := range args {
		switch arg {
		case "--help", "-h":
			fmt.Fprint(a.streams.Out, `Uso: csign desemparejar [--solo-local]

Borra el buzón en el Worker y el emparejamiento local. Con --solo-local borra
solo lo local aunque el Worker no responda, avisando que el buzón remoto puede
seguir vivo.
`)
			return ExitOK
		case "--solo-local":
			soloLocal = true
		default:
			return a.fail(ExitUsage, "desemparejar no acepta ese argumento")
		}
	}
	cfg, err := config.LoadConfig()
	if err != nil {
		if errors.Is(err, config.ErrNotPaired) {
			fmt.Fprintln(a.streams.Out, "Sin emparejar.")
			return ExitUnpaired
		}
		if errors.Is(err, config.ErrInvalidIdentity) {
			return a.fail(ExitVerification, "La configuración local no es válida.")
		}
		return a.fail(ExitUnpaired, "No se pudo leer la configuración local.")
	}
	if soloLocal {
		if err := config.DeleteSecrets(); err != nil {
			return a.fail(ExitUnpaired, "El llavero no está disponible; no se pudo borrar el emparejamiento local.")
		}
		if err := config.DeleteConfig(); err != nil {
			return a.fail(ExitUnpaired, "No se pudo borrar la configuración local.")
		}
		a.pairingChanged()
		fmt.Fprintln(a.streams.Err, "Aviso: se borró solo el emparejamiento local; el buzón remoto puede seguir vivo.")
		fmt.Fprintln(a.streams.Out, "Emparejamiento local eliminado.")
		return ExitOK
	}
	ident, err := config.LoadIdentity(cfg)
	if err != nil {
		if errors.Is(err, config.ErrInvalidIdentity) {
			return a.fail(ExitVerification, "La identidad guardada no pasó la verificación.")
		}
		if errors.Is(err, config.ErrKeyringUnavailable) {
			return a.fail(ExitUnpaired, "El llavero no está disponible.")
		}
		return a.fail(ExitUnpaired, "Sin emparejar.")
	}
	defer clear(ident.Root)
	defer clear([]byte(ident.PCSig))
	client, err := workerClient(cfg.URL, a.deps)
	if err != nil {
		return a.fail(ExitUnpaired, "La URL configurada del Worker no es válida; usa 'csign desemparejar --solo-local' para borrar solo lo local.")
	}
	defer client.CloseIdleConnections()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := client.DeleteMailbox(ctx, ident.PCToken, cfg.Mailbox); err != nil {
		var apiErr *worker.APIError
		if !(errors.As(err, &apiErr) && apiErr.Status == http.StatusUnauthorized) {
			return a.fail(ExitNetwork, "No se pudo borrar el buzón en el Worker; el buzón remoto puede seguir vivo. Usa 'csign desemparejar --solo-local' para borrar solo lo local.")
		}
	}
	if err := config.DeleteSecrets(); err != nil {
		return a.fail(ExitUnpaired, "El llavero no está disponible; no se pudo borrar el emparejamiento local.")
	}
	if err := config.DeleteConfig(); err != nil {
		return a.fail(ExitUnpaired, "No se pudo borrar la configuración local.")
	}
	a.pairingChanged()
	fmt.Fprintln(a.streams.Out, "Emparejamiento eliminado.")
	return ExitOK
}
