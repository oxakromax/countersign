package agent

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"sync"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/argon2"
)

const (
	vaultVersion = 1
	argonTime    = uint32(3)
	argonMemory  = uint32(64 * 1024) // KiB = 64 MiB
	argonThreads = uint8(1)
	argonKeyLen  = uint32(32)
	saltLen      = 16
	nonceLen     = 12
	minPINRunes  = 6
	maxPINRunes  = 64
	pinLockout   = 30 * time.Second
	maxPINErrors = 5
)

var savedNameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)

type vaultEntryJSON struct {
	Name  string `json:"name"`
	Type  string `json:"type"`
	Value string `json:"value"`
}

type vaultFile struct {
	Version int    `json:"version"`
	Salt    []byte `json:"salt"`
	Nonce   []byte `json:"nonce"`
	CT      []byte `json:"ct"`
}

type vaultStore struct {
	mu           sync.Mutex
	path         string
	now          func() time.Time
	key          []byte
	open         bool
	fails        int
	blockedUntil time.Time
}

func newVaultStore(path string, now func() time.Time) *vaultStore {
	return &vaultStore{path: path, now: now}
}

func validatePIN(pin string) error {
	if !utf8.ValidString(pin) {
		return ErrInvalidPIN
	}
	n := utf8.RuneCountInString(pin)
	if n < minPINRunes || n > maxPINRunes {
		return ErrInvalidPIN
	}
	return nil
}

func deriveKey(pin string, salt []byte) []byte {
	return argon2.IDKey([]byte(pin), salt, argonTime, argonMemory, argonThreads, argonKeyLen)
}

func randomBytes(n int) ([]byte, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return nil, err
	}
	return b, nil
}

func validateEntries(entries []vaultEntryJSON) error {
	seen := make(map[string]bool)
	for _, e := range entries {
		if !savedNameRE.MatchString(e.Name) || !validValueType(e.Type) ||
			!utf8.ValidString(e.Value) || seen[e.Name] {
			return ErrCorruptVault
		}
		seen[e.Name] = true
	}
	return nil
}

func encryptEntries(key []byte, entries []vaultEntryJSON) (nonce, ct []byte, err error) {
	if entries == nil {
		entries = []vaultEntryJSON{}
	}
	plain, err := json.Marshal(entries)
	if err != nil {
		return nil, nil, err
	}
	defer zeroBytes(plain)
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, nil, err
	}
	nonce, err = randomBytes(nonceLen)
	if err != nil {
		return nil, nil, err
	}
	ct = gcm.Seal(nil, nonce, plain, nil)
	return nonce, ct, nil
}

func decryptEntries(key []byte, f vaultFile) ([]vaultEntryJSON, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, ErrWrongPIN
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, ErrWrongPIN
	}
	plain, err := gcm.Open(nil, f.Nonce, f.CT, nil)
	if err != nil {
		return nil, ErrWrongPIN
	}
	defer zeroBytes(plain)
	var entries []vaultEntryJSON
	if err := json.Unmarshal(plain, &entries); err != nil {
		return nil, ErrCorruptVault
	}
	if err := validateEntries(entries); err != nil {
		return nil, err
	}
	return entries, nil
}

func readVaultFile(path string) (vaultFile, error) {
	info, err := os.Lstat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return vaultFile{}, ErrNoVault
		}
		return vaultFile{}, fmt.Errorf("no se pudo abrir la bóveda: %w", err)
	}
	if !info.Mode().IsRegular() {
		return vaultFile{}, ErrVaultPermissions
	}
	if info.Mode().Perm()&0o077 != 0 {
		return vaultFile{}, ErrVaultPermissions
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return vaultFile{}, fmt.Errorf("no se pudo leer la bóveda: %w", err)
	}
	var f vaultFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return vaultFile{}, ErrCorruptVault
	}
	if f.Version != vaultVersion || len(f.Salt) != saltLen || len(f.Nonce) != nonceLen || len(f.CT) < 16 {
		return vaultFile{}, ErrCorruptVault
	}
	return f, nil
}

func writeVaultFile(path string, salt, nonce, ct []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("no se pudo crear el directorio de la bóveda: %w", err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return fmt.Errorf("no se pudieron ajustar los permisos del directorio: %w", err)
	}
	raw, err := json.Marshal(vaultFile{Version: vaultVersion, Salt: salt, Nonce: nonce, CT: ct})
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	tmp, err := os.CreateTemp(dir, ".boveda-*.tmp")
	if err != nil {
		return fmt.Errorf("no se pudo escribir la bóveda: %w", err)
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		return fmt.Errorf("no se pudieron ajustar los permisos de la bóveda: %w", err)
	}
	if _, err := tmp.Write(raw); err != nil {
		tmp.Close()
		return fmt.Errorf("no se pudo escribir la bóveda: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("no se pudo cerrar la bóveda: %w", err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("no se pudo guardar la bóveda: %w", err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		return fmt.Errorf("no se pudieron ajustar los permisos de la bóveda: %w", err)
	}
	return nil
}

// Create creates a new vault encrypted with pin. It does not leave it open.
func (v *vaultStore) Create(pin string) error {
	if err := validatePIN(pin); err != nil {
		return err
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.open {
		return ErrVaultExists
	}
	if _, err := os.Lstat(v.path); err == nil {
		return ErrVaultExists
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("no se pudo comprobar la bóveda: %w", err)
	}
	salt, err := randomBytes(saltLen)
	if err != nil {
		return err
	}
	key := deriveKey(pin, salt)
	defer zeroBytes(key)
	nonce, ct, err := encryptEntries(key, []vaultEntryJSON{})
	if err != nil {
		return err
	}
	if err := writeVaultFile(v.path, salt, nonce, ct); err != nil {
		return err
	}
	v.fails = 0
	v.blockedUntil = time.Time{}
	return nil
}

// Unlock derives the key and verifies the vault. Five consecutive failures
// block further attempts for 30 seconds.
func (v *vaultStore) Unlock(pin string) error {
	if err := validatePIN(pin); err != nil {
		return err
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.open {
		return nil
	}
	now := v.now()
	if !v.blockedUntil.IsZero() {
		if now.Before(v.blockedUntil) {
			return ErrRateLimited
		}
		v.blockedUntil = time.Time{}
	}
	f, err := readVaultFile(v.path)
	if err != nil {
		return err
	}
	key := deriveKey(pin, f.Salt)
	if _, err := decryptEntries(key, f); err != nil {
		zeroBytes(key)
		if errors.Is(err, ErrWrongPIN) || errors.Is(err, ErrCorruptVault) {
			v.fails++
			if v.fails >= maxPINErrors {
				v.blockedUntil = v.now().Add(pinLockout)
			}
		}
		return err
	}
	if v.key != nil {
		zeroBytes(v.key)
	}
	v.key = key
	v.open = true
	v.fails = 0
	v.blockedUntil = time.Time{}
	return nil
}

// Lock forgets the derived key in memory.
func (v *vaultStore) Lock() {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.key != nil {
		zeroBytes(v.key)
		v.key = nil
	}
	v.open = false
}

func (v *vaultStore) IsOpen() bool {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.open
}

func (v *vaultStore) entriesLocked() ([]vaultEntryJSON, vaultFile, error) {
	if !v.open || len(v.key) != int(argonKeyLen) {
		return nil, vaultFile{}, ErrUnavailable
	}
	f, err := readVaultFile(v.path)
	if err != nil {
		return nil, vaultFile{}, err
	}
	entries, err := decryptEntries(v.key, f)
	if err != nil {
		return nil, vaultFile{}, err
	}
	return entries, f, nil
}

func (v *vaultStore) writeEntriesLocked(entries []vaultEntryJSON, salt []byte) error {
	nonce, ct, err := encryptEntries(v.key, entries)
	if err != nil {
		return err
	}
	return writeVaultFile(v.path, salt, nonce, ct)
}

// Add stores a new named value. Requires an open vault.
func (v *vaultStore) Add(name, typ, value string) error {
	if !savedNameRE.MatchString(name) || !validValueType(typ) || !utf8.ValidString(value) {
		return ErrInvalid
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	entries, f, err := v.entriesLocked()
	if err != nil {
		return err
	}
	for _, e := range entries {
		if e.Name == name {
			return ErrEntryExists
		}
	}
	entries = append(entries, vaultEntryJSON{Name: name, Type: typ, Value: value})
	return v.writeEntriesLocked(entries, f.Salt)
}

// Remove deletes a named value. Requires an open vault.
func (v *vaultStore) Remove(name string) error {
	if !savedNameRE.MatchString(name) {
		return ErrInvalid
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	entries, f, err := v.entriesLocked()
	if err != nil {
		return err
	}
	out := entries[:0]
	found := false
	for _, e := range entries {
		if e.Name == name {
			found = true
			continue
		}
		out = append(out, e)
	}
	if !found {
		return ErrNotFound
	}
	return v.writeEntriesLocked(out, f.Salt)
}

// List returns names and types only, sorted by name. Requires an open vault.
func (v *vaultStore) List() ([]VaultEntry, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	entries, _, err := v.entriesLocked()
	if err != nil {
		return nil, err
	}
	out := make([]VaultEntry, 0, len(entries))
	for _, e := range entries {
		out = append(out, VaultEntry{Name: e.Name, Type: e.Type})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// entries returns the decrypted vault entries for local approval. Requires an
// open vault.
func (v *vaultStore) entries() ([]vaultEntryJSON, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	entries, _, err := v.entriesLocked()
	if err != nil {
		return nil, err
	}
	return entries, nil
}
