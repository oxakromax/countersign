package agent

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"strings"
	"syscall"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/protocol"
)

func escapeZenityMarkup(s string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(s)
}

func singleLine(s string) string {
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	return strings.TrimSpace(s)
}

func requesterLabel(s string) string {
	if s == "" {
		return "desconocido"
	}
	return s
}

func buildApprovalText(req LocalRequest) string {
	var b strings.Builder
	requester := requesterLabel(req.Requester)
	fmt.Fprintf(&b, "Solicitud de este PC\n\nescrito por %s, sin verificar\n\n", requester)
	b.WriteString("Motivo:\n")
	if req.Reason == "" {
		b.WriteString("(sin motivo)\n")
	} else {
		b.WriteString(req.Reason)
		b.WriteByte('\n')
	}
	b.WriteString("\nComando:\n")
	if len(req.Command) == 0 {
		b.WriteString("(ningún comando)\n")
	} else {
		for _, arg := range req.Command {
			b.WriteString(arg)
			b.WriteByte('\n')
		}
	}
	b.WriteString("\nCarpeta:\n")
	if req.Cwd == "" {
		b.WriteString("(no indicada)\n")
	} else {
		b.WriteString(req.Cwd)
		b.WriteByte('\n')
	}
	b.WriteString("\nCampos pedidos:\n")
	if len(req.Inputs) == 0 {
		b.WriteString("(ninguno)\n")
	} else {
		for _, in := range req.Inputs {
			label := in.Label
			if label == "" {
				label = in.Name
			}
			tipo := "secreto"
			if in.Type == typeText {
				tipo = "texto"
			}
			fmt.Fprintf(&b, "- %s (%s, %s)", label, in.Name, tipo)
			if in.Saved != "" {
				fmt.Fprintf(&b, " [guardado: %s]", in.Saved)
			}
			b.WriteByte('\n')
		}
	}
	return b.String()
}

func runZenity(ctx context.Context, zenity string, args []string) ([]byte, int, error) {
	cmd := exec.CommandContext(ctx, zenity, args...)
	cmd.Stdin = nil
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = io.Discard
	cmd.WaitDelay = 2 * time.Second
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		}
		return nil
	}
	err := cmd.Run()
	if ctx.Err() != nil {
		return nil, 0, ctx.Err()
	}
	if err == nil {
		return stdout.Bytes(), 0, nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		return stdout.Bytes(), exitErr.ExitCode(), nil
	}
	return nil, 0, err
}

func (s *Server) askQuestion(ctx context.Context, text string) (bool, error) {
	args := []string{
		"--question",
		"--no-markup",
		"--title=Visto Bueno: aprobar solicitud",
		"--width=640",
		"--ok-label=Aprobar",
		"--cancel-label=Rechazar",
		"--text=" + text,
	}
	_, code, err := runZenity(ctx, s.zenity, args)
	if err != nil {
		return false, err
	}
	switch code {
	case 0:
		return true, nil
	case 1, 5:
		return false, nil
	default:
		return false, errors.New("la ventana de aprobación falló")
	}
}

func (s *Server) askValue(ctx context.Context, in protocol.Input) (string, bool, error) {
	label := in.Label
	if label == "" {
		label = in.Name
	}
	title := "Visto Bueno: " + singleLine(in.Name)
	if label != "" {
		title = "Visto Bueno: " + singleLine(label) + " (" + singleLine(in.Name) + ")"
	}
	var args []string
	if in.Type == typeSecret {
		// zenity reads the secret from the person and prints it on stdout;
		// it never goes through argv.
		args = []string{
			"--password",
			"--title=" + title,
			"--ok-label=Aceptar",
			"--cancel-label=Cancelar",
		}
	} else {
		args = []string{
			"--entry",
			"--title=" + title,
			"--text=" + escapeZenityMarkup("Escribe el valor para "+label),
			"--ok-label=Aceptar",
			"--cancel-label=Cancelar",
		}
	}
	out, code, err := runZenity(ctx, s.zenity, args)
	if err != nil {
		return "", false, err
	}
	switch code {
	case 0:
		return strings.TrimRight(string(out), "\r\n"), false, nil
	case 1, 5:
		return "", true, nil
	default:
		return "", false, errors.New("no se pudo pedir el valor en la ventana")
	}
}

// ApproveLocal handles a same-PC approval. With at least one desktop app
// watching, the request is registered and sent to the app without starting
// zenity; otherwise it uses the local zenity window (which requires an open
// vault).
func (s *Server) ApproveLocal(ctx context.Context, req LocalRequest) (LocalDecision, error) {
	if len(req.Inputs) > maxInputs {
		return LocalDecision{}, ErrInvalid
	}
	for _, in := range req.Inputs {
		if !validValueType(in.Type) || (in.Saved != "" && !savedNameRE.MatchString(in.Saved)) {
			return LocalDecision{}, ErrInvalid
		}
	}
	if !req.Expires.IsZero() && !s.now().Before(req.Expires) {
		return LocalDecision{}, ErrExpired
	}
	p, viaGUI, err := s.registerPending(req)
	if err != nil {
		return LocalDecision{}, err
	}
	if viaGUI {
		return s.waitPending(ctx, p, req)
	}
	return s.approveWithZenity(ctx, req)
}

// approveWithZenity shows the local approval window. If the vault is closed
// it returns ErrUnavailable without starting zenity. After approval, inputs
// whose Saved name exists in the vault with a compatible type are filled from
// it; the rest are prompted for with zenity.
func (s *Server) approveWithZenity(ctx context.Context, req LocalRequest) (LocalDecision, error) {
	if !req.Expires.IsZero() && !s.now().Before(req.Expires) {
		return LocalDecision{}, ErrExpired
	}
	if !s.vault.IsOpen() {
		return LocalDecision{}, ErrUnavailable
	}
	actx, cleanup, err := s.registerApproval(ctx)
	if err != nil {
		return LocalDecision{}, err
	}
	defer cleanup()

	approved, err := s.askQuestion(actx, buildApprovalText(req))
	if err != nil {
		return LocalDecision{}, s.approvalError(ctx, err)
	}
	if !approved {
		return LocalDecision{Approved: false}, nil
	}

	entries, err := s.vault.entries()
	if err != nil {
		if errors.Is(err, ErrUnavailable) {
			return LocalDecision{}, ErrUnavailable
		}
		return LocalDecision{}, s.approvalError(ctx, err)
	}
	byName := make(map[string]vaultEntryJSON, len(entries))
	for _, e := range entries {
		byName[e.Name] = e
	}
	values := make([]string, len(req.Inputs))
	for i, in := range req.Inputs {
		if in.Saved != "" {
			if e, ok := byName[in.Saved]; ok && typeCompatible(e.Type, in.Type) {
				values[i] = e.Value
				continue
			}
		}
		value, canceled, err := s.askValue(actx, in)
		if err != nil {
			return LocalDecision{}, s.approvalError(ctx, err)
		}
		if canceled {
			return LocalDecision{Approved: false}, nil
		}
		values[i] = value
	}
	if !s.vault.IsOpen() {
		return LocalDecision{}, ErrUnavailable
	}
	return LocalDecision{Approved: true, Values: values}, nil
}

func (s *Server) approvalError(parent context.Context, err error) error {
	if parent.Err() != nil {
		return parent.Err()
	}
	if !s.vault.IsOpen() {
		return ErrUnavailable
	}
	if errors.Is(err, context.Canceled) {
		return context.Canceled
	}
	return err
}
