package config

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// ErrPairingLocked means another process is storing a pairing right now.
var ErrPairingLocked = errors.New("otro proceso está guardando un emparejamiento")

// LockPairing takes the lock held while a pairing is stored, so the terminal
// and the agent never mix the keys of one with the configuration of another.
// It waits until ctx ends. The system frees the lock if the process dies.
func LockPairing(ctx context.Context) (release func(), err error) {
	p, err := Path()
	if err != nil {
		return nil, err
	}
	dir := filepath.Dir(p)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("no se pudo crear el directorio de configuración: %w", err)
	}
	f, err := os.OpenFile(filepath.Join(dir, "emparejar.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("no se pudo abrir el bloqueo: %w", err)
	}
	for {
		locked, err := tryLock(f)
		if err != nil {
			_ = f.Close()
			return nil, fmt.Errorf("no se pudo tomar el bloqueo: %w", err)
		}
		if locked {
			return func() { _ = f.Close() }, nil
		}
		select {
		case <-ctx.Done():
			_ = f.Close()
			return nil, ErrPairingLocked
		case <-time.After(50 * time.Millisecond):
		}
	}
}
