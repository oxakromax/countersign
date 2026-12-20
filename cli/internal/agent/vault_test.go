package agent

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newTestVault(t *testing.T, now func() time.Time) (*vaultStore, string) {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "countersign", "boveda")
	return newVaultStore(path, now), path
}

func TestVaultCreateUnlockAddListRemove(t *testing.T) {
	v, path := newTestVault(t, time.Now)
	pin := "123456"
	if err := v.Create(pin); err != nil {
		t.Fatalf("create: %v", err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("permisos de bóveda inesperados: %o", info.Mode().Perm())
	}
	dirInfo, err := os.Stat(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	if dirInfo.Mode().Perm() != 0o700 {
		t.Fatalf("permisos del directorio inesperados: %o", dirInfo.Mode().Perm())
	}
	if v.IsOpen() {
		t.Fatalf("crear no debe dejar la bóveda abierta")
	}
	if err := v.Unlock("000000"); !errors.Is(err, ErrWrongPIN) {
		t.Fatalf("PIN erróneo debió fallar")
	}
	if v.IsOpen() {
		t.Fatalf("PIN erróneo no debe abrir la bóveda")
	}
	if err := v.Unlock(pin); err != nil {
		t.Fatalf("unlock: %v", err)
	}
	if err := v.Add("token-npm", "secret", "valor-secreto"); err != nil {
		t.Fatalf("add secret: %v", err)
	}
	if err := v.Add("usuario", "text", "valor-texto"); err != nil {
		t.Fatalf("add text: %v", err)
	}
	if err := v.Add("token-npm", "secret", "otro"); !errors.Is(err, ErrEntryExists) {
		t.Fatalf("nombre duplicado debió rechazarse")
	}
	if err := v.Add("MAL", "secret", "x"); !errors.Is(err, ErrInvalid) {
		t.Fatalf("nombre inválido debió rechazarse")
	}
	if err := v.Add("vacio", "otro", "x"); !errors.Is(err, ErrInvalid) {
		t.Fatalf("tipo inválido debió rechazarse")
	}
	entries, err := v.List()
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	if len(entries) != 2 || entries[0].Name != "token-npm" || entries[0].Type != "secret" ||
		entries[1].Name != "usuario" || entries[1].Type != "text" {
		t.Fatalf("listado inesperado: %+v", entries)
	}
	info, err = os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("permisos tras agregar: %o", info.Mode().Perm())
	}
	if err := v.Remove("no-existe"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("quitar inexistente debió fallar")
	}
	if err := v.Remove("token-npm"); err != nil {
		t.Fatalf("remove: %v", err)
	}
	entries, err = v.List()
	if err != nil || len(entries) != 1 || entries[0].Name != "usuario" {
		t.Fatalf("listado tras quitar inesperado")
	}
	v.Lock()
	if v.IsOpen() {
		t.Fatalf("lock no cerró la bóveda")
	}
	if _, err := v.List(); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("listar con bóveda cerrada debió devolver ErrUnavailable")
	}
	if err := v.Unlock(pin); err != nil {
		t.Fatalf("reabrir: %v", err)
	}
	if _, err := v.List(); err != nil {
		t.Fatalf("listar tras reabrir: %v", err)
	}
}

func TestVaultPINRules(t *testing.T) {
	v, _ := newTestVault(t, time.Now)
	for _, pin := range []string{"", "12345", strings.Repeat("a", 65)} {
		if err := v.Create(pin); !errors.Is(err, ErrInvalidPIN) {
			t.Fatalf("PIN de largo inválido debió rechazarse")
		}
	}
	if err := v.Create("ññññññ"); err != nil {
		t.Fatalf("PIN de 6 caracteres debió aceptarse: %v", err)
	}
	if err := v.Create("123456"); !errors.Is(err, ErrVaultExists) {
		t.Fatalf("crear sobre bóveda existente debió fallar")
	}
	if err := v.Unlock("12345"); !errors.Is(err, ErrInvalidPIN) {
		t.Fatalf("unlock con PIN corto debió rechazarse")
	}
}

func TestVaultTamperedFileFails(t *testing.T) {
	v, path := newTestVault(t, time.Now)
	if err := v.Create("123456"); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var f vaultFile
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	f.CT[len(f.CT)-1] ^= 0xff
	raw, err = json.Marshal(f)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := v.Unlock("123456"); !errors.Is(err, ErrWrongPIN) {
		t.Fatalf("archivo alterado debió fallar por GCM, got %v", err)
	}
	if v.IsOpen() {
		t.Fatalf("archivo alterado no debe abrir la bóveda")
	}
}

func TestVaultRejectsUnsafePermissions(t *testing.T) {
	v, path := newTestVault(t, time.Now)
	if err := v.Create("123456"); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := v.Unlock("123456"); !errors.Is(err, ErrVaultPermissions) {
		t.Fatalf("permisos inseguros debieron rechazarse")
	}
}

func TestVaultMissing(t *testing.T) {
	v, _ := newTestVault(t, time.Now)
	if err := v.Unlock("123456"); !errors.Is(err, ErrNoVault) {
		t.Fatalf("unlock sin bóveda debió devolver ErrNoVault")
	}
}

func TestVaultRateLimitWithFakeClock(t *testing.T) {
	now := time.Date(2026, 5, 6, 7, 8, 9, 0, time.UTC)
	v, _ := newTestVault(t, func() time.Time { return now })
	if err := v.Create("123456"); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		if err := v.Unlock("000000"); !errors.Is(err, ErrWrongPIN) {
			t.Fatalf("intento %d debió ser PIN erróneo", i)
		}
	}
	if err := v.Unlock("123456"); !errors.Is(err, ErrRateLimited) {
		t.Fatalf("tras 5 errores debe bloquear incluso el PIN correcto")
	}
	now = now.Add(29 * time.Second)
	if err := v.Unlock("123456"); !errors.Is(err, ErrRateLimited) {
		t.Fatalf("a los 29 s aún debe estar limitado")
	}
	now = now.Add(2 * time.Second)
	if err := v.Unlock("123456"); err != nil {
		t.Fatalf("a los 31 s el PIN correcto debe funcionar: %v", err)
	}
	if !v.IsOpen() {
		t.Fatalf("la bóveda debió quedar abierta")
	}
}
