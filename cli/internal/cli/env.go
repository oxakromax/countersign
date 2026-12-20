package cli

import (
	"errors"
	"regexp"

	"github.com/oxakromax/countersign/cli/internal/envrules"
)

var (
	inputNameRE = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,63}$`)
	savedNameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)
)

func validateInputName(name string) error {
	if !inputNameRE.MatchString(name) {
		return errors.New("nombre de campo inválido")
	}
	if envrules.IsDangerousDestination(name) {
		return errors.New("nombre de campo peligroso o no permitido")
	}
	return nil
}

// validateEnvName is kept for environment-delivered fields; it applies the
// same identifier and dangerous-name rules.
func validateEnvName(name string) error {
	if !inputNameRE.MatchString(name) {
		return errors.New("nombre de variable de entorno inválido")
	}
	if envrules.IsDangerousDestination(name) {
		return errors.New("nombre de variable de entorno peligroso o no permitido")
	}
	return nil
}

func validateSavedName(name string) error {
	if !savedNameRE.MatchString(name) {
		return errors.New("nombre de credencial guardada inválido")
	}
	return nil
}
