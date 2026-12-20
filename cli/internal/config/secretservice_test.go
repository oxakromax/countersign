//go:build secretservice

// Prueba contra el Secret Service real de la sesión (no el simulado). Usa un
// servicio aparte y lo borra al terminar. Correr con:
//
//	go test -tags secretservice -run TestRealSecretService ./internal/config/
package config

import (
	"errors"
	"testing"

	"github.com/zalando/go-keyring"
)

func TestRealSecretService(t *testing.T) {
	const svc, user = "countersign-prueba-ss", "sonda"
	if err := keyring.Set(svc, user, "valor-falso-123"); err != nil {
		t.Fatalf("set: %v", err)
	}
	got, err := keyring.Get(svc, user)
	if err != nil || got != "valor-falso-123" {
		t.Fatalf("get: %q %v", got, err)
	}
	if err := keyring.Delete(svc, user); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if _, err := keyring.Get(svc, user); !errors.Is(err, keyring.ErrNotFound) {
		t.Fatalf("tras borrar: %v", err)
	}
}
