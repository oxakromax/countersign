package config

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/zalando/go-keyring"
)

func testConfig(t *testing.T) (Config, []byte, []byte, string) {
	t.Helper()
	keyring.MockInit()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("USERPROFILE", os.Getenv("HOME"))
	mailbox := protocol.NewID()
	pair := make([]byte, 32)
	_, _ = rand.Read(pair)
	keys, err := protocol.DeriveKeys(pair, mailbox)
	if err != nil {
		t.Fatal(err)
	}
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ec, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	spki, err := x509.MarshalPKIXPublicKey(&ec.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	pcToken := protocol.B64(make([]byte, 32))
	cfg := Config{
		Version:   1,
		URL:       "https://worker.example",
		Mailbox:   mailbox,
		PCPub:     protocol.B64(pub),
		PCName:    "pc-prueba",
		PhoneName: "POCO falso",
		PhoneSPKI: protocol.B64(spki),
	}
	_ = keys
	return cfg, pair, priv.Seed(), pcToken
}

func TestSaveLoadConfigMode(t *testing.T) {
	cfg, _, _, _ := testConfig(t)
	if err := SaveConfig(cfg); err != nil {
		t.Fatal(err)
	}
	p, err := Path()
	if err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && st.Mode().Perm() != 0o600 {
		t.Fatalf("modo %o, quiero 0600", st.Mode().Perm())
	}
	dirSt, err := os.Stat(filepath.Dir(p))
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && dirSt.Mode().Perm() != 0o700 {
		t.Fatalf("modo del directorio %o, quiero 0700", dirSt.Mode().Perm())
	}
	got, err := LoadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if got != cfg {
		t.Fatalf("config distinta: %+v != %+v", got, cfg)
	}
	if err := DeleteConfig(); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadConfig(); !errors.Is(err, ErrNotPaired) {
		t.Fatalf("tras borrar: %v", err)
	}
}

func TestSecretsInKeyringNeverOnDisk(t *testing.T) {
	cfg, pair, seed, token := testConfig(t)
	if err := SaveSecrets(pair, seed, token); err != nil {
		t.Fatal(err)
	}
	if err := SaveConfig(cfg); err != nil {
		t.Fatal(err)
	}
	ident, err := LoadIdentity(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(ident.PCSig.Public().(ed25519.PublicKey), mustPub(t, cfg.PCPub)) {
		t.Fatal("clave pública distinta")
	}
	if string(ident.PCToken) != token {
		t.Fatal("token distinto")
	}
	if string(ident.Keys.PhoneToken) == "" {
		t.Fatal("phone token vacío")
	}
	// Verify no secret material was written under HOME.
	secrets := []string{protocol.B64(pair), protocol.B64(seed), token, ident.Keys.PhoneToken}
	err = filepath.Walk(os.Getenv("HOME"), func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return err
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, s := range secrets {
			if strings.Contains(string(raw), s) {
				t.Fatalf("secreto encontrado en disco en %s", path)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := DeleteSecrets(); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadIdentity(cfg); !errors.Is(err, ErrNotPaired) {
		t.Fatalf("tras borrar secretos: %v", err)
	}
}

func mustPub(t *testing.T, b64 string) ed25519.PublicKey {
	t.Helper()
	b, err := protocol.UnB64(b64)
	if err != nil {
		t.Fatal(err)
	}
	return ed25519.PublicKey(b)
}

func TestKeyringUnavailableFailsClosed(t *testing.T) {
	cfg, pair, seed, token := testConfig(t)
	keyring.MockInitWithError(errors.New("sin servicio"))
	if err := CheckKeyring(); !errors.Is(err, ErrKeyringUnavailable) {
		t.Fatalf("CheckKeyring: %v", err)
	}
	if err := SaveSecrets(pair, seed, token); !errors.Is(err, ErrKeyringUnavailable) {
		t.Fatalf("SaveSecrets: %v", err)
	}
	if _, err := LoadIdentity(cfg); !errors.Is(err, ErrKeyringUnavailable) {
		t.Fatalf("LoadIdentity: %v", err)
	}
	if err := DeleteSecrets(); !errors.Is(err, ErrKeyringUnavailable) {
		t.Fatalf("DeleteSecrets: %v", err)
	}
	p, err := Path()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("se escribió configuración con llavero ausente: %v", err)
	}
}

func TestIdentityMismatch(t *testing.T) {
	cfg, pair, seed, token := testConfig(t)
	if err := SaveSecrets(pair, seed, token); err != nil {
		t.Fatal(err)
	}
	cfg.PCPub = protocol.B64(make([]byte, ed25519.PublicKeySize))
	if _, err := LoadIdentity(cfg); !errors.Is(err, ErrInvalidIdentity) {
		t.Fatalf("clave pública alterada aceptada: %v", err)
	}
	cfg.PCPub = protocol.B64(make([]byte, ed25519.PublicKeySize))
	cfg.PhoneSPKI = "%%%"
	if _, err := LoadIdentity(cfg); !errors.Is(err, ErrInvalidIdentity) {
		t.Fatalf("SPKI inválida aceptada: %v", err)
	}
}

func TestMissingKeyEntry(t *testing.T) {
	cfg, pair, seed, token := testConfig(t)
	if err := SaveSecrets(pair, seed, token); err != nil {
		t.Fatal(err)
	}
	if err := keyring.Delete(service, userRoot); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadIdentity(cfg); !errors.Is(err, ErrNotPaired) {
		t.Fatalf("falta entrada: %v", err)
	}
}
