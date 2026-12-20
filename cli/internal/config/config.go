// Package config stores the non-secret pairing state on disk and the secret
// material in the system Secret Service (through go-keyring). Secret keys and
// tokens are never written to disk.
package config

import (
	"crypto/ed25519"
	"crypto/hmac"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

const (
	service       = "countersign"
	userRoot      = "root"
	userPCSigSeed = "pc-sig-seed"
	userPCToken   = "pc-token"
)

var (
	// ErrNotPaired means there is no local pairing (or a required keyring entry is missing).
	ErrNotPaired = errors.New("no hay emparejamiento")
	// ErrKeyringUnavailable means the Secret Service could not be reached. We fail closed.
	ErrKeyringUnavailable = errors.New("el llavero no está disponible")
	// ErrInvalidIdentity means stored configuration and keyring material disagree or are corrupt.
	ErrInvalidIdentity = errors.New("la identidad guardada no es válida")
)

// Config is the non-secret part of a pairing, stored in
// ~/.config/countersign/config.json with mode 0600.
type Config struct {
	Version   int    `json:"version"`
	URL       string `json:"url"`
	Mailbox   string `json:"mailbox"`
	PCPub     string `json:"pcPub"`
	PCName    string `json:"pcName,omitempty"`
	PhoneName string `json:"phoneName"`
	PhoneSPKI string `json:"phoneSpki"`
	// AutoKey is the current phAuto P-256 SPKI (base64url) delivered by the
	// phone in a v2 ES256 approval, or "" when none is active.
	AutoKey string `json:"autoKey,omitempty"`
}

// Identity is the complete in-memory pairing state needed to make requests.
type Identity struct {
	Config    Config
	Root      []byte
	PCSig     ed25519.PrivateKey
	PCToken   string
	Keys      protocol.Keys
	PhoneSPKI []byte
}

// Path returns ~/.config/countersign/config.json.
func Path() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		if err == nil {
			err = errors.New("HOME vacío")
		}
		return "", fmt.Errorf("no se pudo ubicar el directorio personal: %w", err)
	}
	return filepath.Join(home, ".config", "countersign", "config.json"), nil
}

// LoadConfig reads the non-secret configuration.
func LoadConfig() (Config, error) {
	p, err := Path()
	if err != nil {
		return Config{}, err
	}
	raw, err := os.ReadFile(p)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Config{}, ErrNotPaired
		}
		return Config{}, fmt.Errorf("no se pudo leer la configuración: %w", err)
	}
	var cfg Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return Config{}, fmt.Errorf("%w: configuración ilegible", ErrInvalidIdentity)
	}
	return cfg, nil
}

// SaveConfig atomically writes the non-secret configuration with mode 0600.
func SaveConfig(cfg Config) error {
	p, err := Path()
	if err != nil {
		return err
	}
	dir := filepath.Dir(p)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("no se pudo crear el directorio de configuración: %w", err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return fmt.Errorf("no se pudo ajustar el directorio de configuración: %w", err)
	}
	raw, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	tmp, err := os.CreateTemp(dir, ".config-*.tmp")
	if err != nil {
		return fmt.Errorf("no se pudo crear la configuración temporal: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return fmt.Errorf("no se pudieron ajustar los permisos: %w", err)
	}
	if _, err := tmp.Write(raw); err != nil {
		tmp.Close()
		return fmt.Errorf("no se pudo escribir la configuración: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return fmt.Errorf("no se pudo sincronizar la configuración: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("no se pudo cerrar la configuración: %w", err)
	}
	if err := os.Rename(tmpName, p); err != nil {
		return fmt.Errorf("no se pudo guardar la configuración: %w", err)
	}
	return nil
}

// DeleteConfig removes the local non-secret configuration file.
func DeleteConfig() error {
	p, err := Path()
	if err != nil {
		return err
	}
	if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("no se pudo borrar la configuración: %w", err)
	}
	return nil
}

// CheckKeyring verifies the Secret Service backend is reachable without writing.
func CheckKeyring() error {
	_, err := keyring.Get(service, "__probe__")
	if err == nil || errors.Is(err, keyring.ErrNotFound) {
		return nil
	}
	return fmt.Errorf("%w", ErrKeyringUnavailable)
}

func wrapKeyring(err error) error {
	if errors.Is(err, keyring.ErrNotFound) {
		return ErrNotPaired
	}
	return ErrKeyringUnavailable
}

// SaveSecrets stores the pairing root, the Ed25519 seed and the PC token in
// the Secret Service. On failure it cleans up partial writes and fails closed.
func SaveSecrets(root, seed []byte, pcToken string) error {
	if len(root) != 32 || len(seed) != ed25519.SeedSize || pcToken == "" {
		return errors.New("material de emparejamiento inválido")
	}
	set := func(user, value string) error { return keyring.Set(service, user, value) }
	if err := set(userRoot, protocol.B64(root)); err != nil {
		return wrapKeyring(err)
	}
	if err := set(userPCSigSeed, protocol.B64(seed)); err != nil {
		_ = keyring.Delete(service, userRoot)
		return wrapKeyring(err)
	}
	if err := set(userPCToken, pcToken); err != nil {
		_ = keyring.Delete(service, userRoot)
		_ = keyring.Delete(service, userPCSigSeed)
		return wrapKeyring(err)
	}
	return nil
}

func loadSecret(user string) (string, error) {
	v, err := keyring.Get(service, user)
	if err != nil {
		return "", wrapKeyring(err)
	}
	if v == "" {
		return "", ErrNotPaired
	}
	return v, nil
}

// LoadIdentity combines the config with keyring material and validates consistency.
func LoadIdentity(cfg Config) (*Identity, error) {
	if cfg.Version != 1 {
		return nil, fmt.Errorf("%w: versión de configuración desconocida", ErrInvalidIdentity)
	}
	rootB64, err := loadSecret(userRoot)
	if err != nil {
		return nil, err
	}
	seedB64, err := loadSecret(userPCSigSeed)
	if err != nil {
		return nil, err
	}
	pcToken, err := loadSecret(userPCToken)
	if err != nil {
		return nil, err
	}
	root, err := protocol.UnB64(rootB64)
	if err != nil || len(root) != 32 {
		return nil, fmt.Errorf("%w: raíz de emparejamiento ilegible", ErrInvalidIdentity)
	}
	keys, err := protocol.DeriveKeys(root, cfg.Mailbox)
	if err != nil {
		return nil, fmt.Errorf("%w: no se pudieron derivar las claves", ErrInvalidIdentity)
	}
	seed, err := protocol.UnB64(seedB64)
	if err != nil || len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("%w: clave del PC ilegible", ErrInvalidIdentity)
	}
	priv := ed25519.NewKeyFromSeed(seed)
	pubB64 := protocol.B64(priv.Public().(ed25519.PublicKey))
	if !hmac.Equal([]byte(pubB64), []byte(cfg.PCPub)) {
		return nil, fmt.Errorf("%w: la clave pública del PC no coincide", ErrInvalidIdentity)
	}
	spki, err := protocol.UnB64(cfg.PhoneSPKI)
	if err != nil || len(spki) == 0 {
		return nil, fmt.Errorf("%w: clave pública del celular ilegible", ErrInvalidIdentity)
	}
	return &Identity{
		Config:    cfg,
		Root:      root,
		PCSig:     priv,
		PCToken:   pcToken,
		Keys:      keys,
		PhoneSPKI: spki,
	}, nil
}

// DeleteSecrets removes all pairing keys from the Secret Service.
func DeleteSecrets() error {
	var firstErr error
	for _, user := range []string{userRoot, userPCSigSeed, userPCToken} {
		err := keyring.Delete(service, user)
		if err != nil && !errors.Is(err, keyring.ErrNotFound) && firstErr == nil {
			firstErr = fmt.Errorf("%w", ErrKeyringUnavailable)
		}
	}
	return firstErr
}
