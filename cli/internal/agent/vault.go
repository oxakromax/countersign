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
	vaultVersion = 2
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
	// Sync is syncSent, syncSkip or empty while the phone does not have this
	// value yet.
	Sync string `json:"sync,omitempty"`
	// SyncSeq is the batch that took it there; 0 if it came from the phone.
	SyncSeq int64 `json:"syncSeq,omitempty"`
}

// vaultData is what the vault file encrypts. Version 1 was only the list of
// entries.
type vaultData struct {
	Entries []vaultEntryJSON `json:"entries"`
	// Deleted are names the phone still has to delete.
	Deleted []string   `json:"deleted,omitempty"`
	Sync    *vaultSync `json:"sync,omitempty"`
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
	summary      syncSummary // of the open vault, for the status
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

func vaultGCM(key []byte) (cipher.AEAD, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

func encryptVault(key []byte, data vaultData) (nonce, ct []byte, err error) {
	if data.Entries == nil {
		data.Entries = []vaultEntryJSON{}
	}
	plain, err := json.Marshal(data)
	if err != nil {
		return nil, nil, err
	}
	defer zeroBytes(plain)
	gcm, err := vaultGCM(key)
	if err != nil {
		return nil, nil, err
	}
	nonce, err = randomBytes(nonceLen)
	if err != nil {
		return nil, nil, err
	}
	return nonce, gcm.Seal(nil, nonce, plain, nil), nil
}

func decryptVault(key []byte, f vaultFile) (vaultData, error) {
	gcm, err := vaultGCM(key)
	if err != nil {
		return vaultData{}, ErrWrongPIN
	}
	plain, err := gcm.Open(nil, f.Nonce, f.CT, nil)
	if err != nil {
		return vaultData{}, ErrWrongPIN
	}
	defer zeroBytes(plain)
	var data vaultData
	if f.Version == 1 {
		err = json.Unmarshal(plain, &data.Entries)
	} else {
		err = json.Unmarshal(plain, &data)
	}
	if err != nil || (data.Sync != nil && !data.Sync.valid()) {
		return vaultData{}, ErrCorruptVault
	}
	if err := validateEntries(data.Entries); err != nil {
		return vaultData{}, err
	}
	return data, nil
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
	if f.Version < 1 || f.Version > vaultVersion || len(f.Salt) != saltLen || len(f.Nonce) != nonceLen || len(f.CT) < 16 {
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
	if err := tmp.Sync(); err != nil {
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
	nonce, ct, err := encryptVault(key, vaultData{})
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
	data, err := decryptVault(key, f)
	if err != nil {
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
	v.summary = data.summary()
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
	v.summary = syncSummary{}
}

func (v *vaultStore) syncSummary() syncSummary {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.summary
}

func (v *vaultStore) IsOpen() bool {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.open
}

func (v *vaultStore) dataLocked() (vaultData, vaultFile, error) {
	if !v.open || len(v.key) != int(argonKeyLen) {
		return vaultData{}, vaultFile{}, ErrUnavailable
	}
	f, err := readVaultFile(v.path)
	if err != nil {
		return vaultData{}, vaultFile{}, err
	}
	data, err := decryptVault(v.key, f)
	if err != nil {
		return vaultData{}, vaultFile{}, err
	}
	return data, f, nil
}

// read returns the decrypted content. Requires an open vault.
func (v *vaultStore) read() (vaultData, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	data, _, err := v.dataLocked()
	return data, err
}

// errUnchanged tells update that there is nothing to save.
var errUnchanged = errors.New("sin cambios")

// update changes the content and saves it. If change fails, nothing is saved.
// Requires an open vault.
func (v *vaultStore) update(change func(*vaultData) error) error {
	v.mu.Lock()
	defer v.mu.Unlock()
	data, f, err := v.dataLocked()
	if err != nil {
		return err
	}
	if err := change(&data); errors.Is(err, errUnchanged) {
		return nil
	} else if err != nil {
		return err
	}
	nonce, ct, err := encryptVault(v.key, data)
	if err != nil {
		return err
	}
	if err := writeVaultFile(v.path, f.Salt, nonce, ct); err != nil {
		return err
	}
	v.summary = data.summary()
	return nil
}

// Add stores a new named value. Requires an open vault.
func (v *vaultStore) Add(name, typ, value string) error {
	if !savedNameRE.MatchString(name) || !validValueType(typ) || !utf8.ValidString(value) {
		return ErrInvalid
	}
	return v.update(func(data *vaultData) error {
		if data.find(name) >= 0 {
			return ErrEntryExists
		}
		data.set(vaultEntryJSON{Name: name, Type: typ, Value: value})
		return nil
	})
}

// Remove deletes named values, all or none. Requires an open vault.
func (v *vaultStore) Remove(names ...string) error {
	if len(names) == 0 {
		return ErrInvalid
	}
	for _, name := range names {
		if !savedNameRE.MatchString(name) {
			return ErrInvalid
		}
	}
	return v.update(func(data *vaultData) error {
		for _, name := range names {
			i := data.find(name)
			if i < 0 {
				return ErrNotFound
			}
			data.remove(name)
			// Even if this value was not sent, the phone may have an older one.
			if data.Sync != nil && len(data.Sync.Phone) > 0 {
				data.Deleted = append(data.Deleted, name)
			}
		}
		return nil
	})
}

// List returns names and types only, sorted by name. Requires an open vault.
func (v *vaultStore) List() ([]VaultEntry, error) {
	entries, err := v.entries()
	if err != nil {
		return nil, err
	}
	out := make([]VaultEntry, 0, len(entries))
	for _, e := range entries {
		out = append(out, VaultEntry{Name: e.Name, Type: e.Type, Sync: e.Sync})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// entries returns the decrypted vault entries for local approval. Requires an
// open vault.
func (v *vaultStore) entries() ([]vaultEntryJSON, error) {
	data, err := v.read()
	return data.Entries, err
}
