// Package agent implements the local, same-user process behind `csign agente`:
// a small in-memory store of remembered values, a PIN-protected desktop vault
// and a local approval window. It only listens on a 0600 Unix socket and
// verifies the peer UID.
package agent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"time"

	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/protocol"
)

// Sentinel errors returned locally and mapped from the socket protocol.
var (
	// ErrUnavailable means the vault is closed (or the requested operation is
	// not available until it is unlocked).
	ErrUnavailable = errors.New("la bóveda está cerrada")
	// ErrInvalid means a request, input, value or name is not valid.
	ErrInvalid = errors.New("solicitud inválida")
	// ErrInvalidPIN means the PIN does not meet the 6..64 character rule.
	ErrInvalidPIN = errors.New("el PIN debe tener entre 6 y 64 caracteres")
	// ErrWrongPIN means the PIN failed or the vault file was tampered with.
	ErrWrongPIN = errors.New("PIN incorrecto o bóveda alterada")
	// ErrRateLimited means five wrong PINs in a row block attempts for 30 s.
	ErrRateLimited = errors.New("demasiados PIN incorrectos; espera 30 segundos")
	// ErrNoVault means there is no vault file yet.
	ErrNoVault = errors.New("no hay bóveda; créala con 'csign boveda crear'")
	// ErrVaultExists means creating would overwrite an existing vault.
	ErrVaultExists = errors.New("la bóveda ya existe")
	// ErrNotFound means the requested vault entry does not exist.
	ErrNotFound = errors.New("no se encontró el valor en la bóveda")
	// ErrExpired means the request or remembered value has expired.
	ErrExpired = errors.New("vencido")
	// ErrVaultPermissions means the vault file has unsafe permissions.
	ErrVaultPermissions = errors.New("los permisos de la bóveda no son seguros")
	// ErrCorruptVault means the vault container or its contents are malformed.
	ErrCorruptVault = errors.New("la bóveda está dañada o fue alterada")
	// ErrEntryExists means adding a vault name that already exists.
	ErrEntryExists = errors.New("ya existe un valor con ese nombre en la bóveda")
	// ErrAlreadyRunning means another agent answers on the socket.
	ErrAlreadyRunning = errors.New("el agente ya está en ejecución")
	// ErrNotRunning means no agent answers on the socket.
	ErrNotRunning = errors.New("el agente no está en ejecución; inicia 'csign agente iniciar'")
	// ErrTooMany means the agent already has the maximum number of watch
	// connections from the desktop app.
	ErrTooMany = errors.New("demasiadas conexiones de la app")
)

// maxRemember is the maximum time a value may stay in memory.
const maxRemember = 8 * time.Hour

// Local copies of the wire field types and limits.
const (
	typeSecret = "secret"
	typeText   = "text"
	maxInputs  = 8
)

// Options controls the agent server. Zero values use the XDG defaults and real
// system clock, zenity and session bus.
type Options struct {
	// RuntimeDir is the private directory that holds agente.sock. By default
	// it is $XDG_RUNTIME_DIR/countersign.
	RuntimeDir string
	// DataDir is the private directory that holds the vault file "boveda". By
	// default it is $XDG_DATA_HOME/countersign or ~/.local/share/countersign.
	DataDir string
	// Now returns the current time. Nil uses time.Now.
	Now func() time.Time
	// Zenity is the zenity executable (name or path). Empty uses "zenity".
	Zenity string
	// Session watches for desktop session lock signals. Nil uses the D-Bus
	// session bus (org.freedesktop.ScreenSaver and org.freedesktop.login1).
	Session SessionWatcher
	// StartPairing creates a pairing session. Nil uses the public Worker.
	StartPairing func(ctx context.Context) (*pairing.Session, error)
	// SyncDelay is how long the vault sync waits to group changes. Zero uses
	// the default and a negative value turns the sync off.
	SyncDelay time.Duration
}

// SessionWatcher receives desktop lock notifications. Watch must block until
// ctx is done and call onLock every time the session is locked.
type SessionWatcher interface {
	Watch(ctx context.Context, onLock func()) error
}

// Status is the non-secret summary reported by the agent.
type Status struct {
	VaultOpen  bool     `json:"vaultOpen"`
	Remembered int      `json:"remembered"`
	Saved      []string `json:"saved"`
	// Paired is true when this PC has a pairing, even a damaged one.
	Paired bool `json:"paired"`
	// Phone is the name of the paired phone, safe to display.
	Phone string `json:"phone,omitempty"`
	// Sync describes the vault sync. It is only present with the vault open
	// and a pairing.
	Sync *SyncStatus `json:"sync,omitempty"`
}

// PhoneCatalog is what the phone said it has: names, types and whether an
// automatic rule answers for each, never values.
type PhoneCatalog struct {
	// Active is true once the phone accepted syncing with this vault.
	Active bool `json:"active"`
	// Received is true once the phone sent its list (an old app never does).
	Received bool `json:"received"`
	// Entries are sorted by name. Auto is 0 (no rule that answers now), -1 (no
	// expiry) or the expiry in Unix milliseconds; compare it with the clock.
	Entries []protocol.CatalogEntry `json:"entries"`
}

// SyncStatus is the non-secret state of the vault sync with the phone.
type SyncStatus struct {
	// State is "waiting" (the phone has not accepted yet), "syncing", "ok" or
	// "error".
	State string `json:"state"`
	// Pending is how many changes the phone has not received.
	Pending int `json:"pending"`
}

// PairingProgress is one step of a `pair` connection. Only that connection
// receives it: URI carries the pairing secret.
type PairingProgress struct {
	// State is "qr", "code", "done" or "failed".
	State string `json:"state"`
	// URI is the content of the QR code (state "qr").
	URI string `json:"uri,omitempty"`
	// Expires is when the pairing ends, in RFC 3339 (state "qr").
	Expires string `json:"expires,omitempty"`
	// Phone is the name of the phone (states "code" and "done").
	Phone string `json:"phone,omitempty"`
	// Left is how many times the code can still be typed (state "code").
	Left int `json:"left,omitempty"`
	// Reason is a short code (state "failed").
	Reason string `json:"reason,omitempty"`
}

// PendingInput is the non-secret description of one pending input sent to
// the desktop app. It never carries the value.
type PendingInput struct {
	Name      string `json:"name"`
	Label     string `json:"label"`
	Type      string `json:"type"`
	Saved     string `json:"saved"`
	FromVault bool   `json:"fromVault"`
}

// PendingInfo describes one local request waiting for a decision from the
// desktop app. It never carries input values.
type PendingInfo struct {
	ID        string         `json:"id"`
	Reason    string         `json:"reason"`
	Requester string         `json:"requester"`
	Command   []string       `json:"command"`
	Cwd       string         `json:"cwd"`
	Inputs    []PendingInput `json:"inputs"`
	Expires   string         `json:"expires"`
}

// Event is one line sent by the agent over a watch connection.
type Event struct {
	Event   string           `json:"event"`
	Status  *Status          `json:"status,omitempty"`
	Pair    *PairingProgress `json:"pair,omitempty"`
	Pending *PendingInfo     `json:"pending,omitempty"`
	ID      string           `json:"id,omitempty"`
	Outcome string           `json:"outcome,omitempty"`
}

// LocalRequest describes a same-PC request shown in the local approval window.
type LocalRequest struct {
	Mailbox   string           `json:"mailbox"`
	Reason    string           `json:"reason"`
	Requester string           `json:"requester"`
	Command   []string         `json:"command"`
	Cwd       string           `json:"cwd"`
	Inputs    []protocol.Input `json:"inputs"`
	Expires   time.Time        `json:"expires"`
}

// LocalDecision is the result of the local approval window. Values has the
// same length and order as LocalRequest.Inputs when Approved is true.
type LocalDecision struct {
	Approved bool     `json:"approved"`
	Values   []string `json:"values"`
}

// VaultEntry is the public metadata of a vault item, without its value.
type VaultEntry struct {
	Name string `json:"name"`
	Type string `json:"type"`
	// Sync is "sent" if the phone was sent this value, "skip" if it cannot be
	// sent and empty while it waits.
	Sync string `json:"sync,omitempty"`
}

func resolveRuntimeDir(opts Options) (string, error) {
	if opts.RuntimeDir != "" {
		return opts.RuntimeDir, nil
	}
	xdg := os.Getenv("XDG_RUNTIME_DIR")
	if xdg == "" {
		return "", errors.New("XDG_RUNTIME_DIR no está definido; no se puede ubicar el socket del agente")
	}
	if !filepath.IsAbs(xdg) {
		return "", errors.New("XDG_RUNTIME_DIR debe ser una ruta absoluta")
	}
	return filepath.Join(xdg, "countersign"), nil
}

func resolveDataDir(opts Options) (string, error) {
	if opts.DataDir != "" {
		return opts.DataDir, nil
	}
	if xdg := os.Getenv("XDG_DATA_HOME"); xdg != "" {
		if !filepath.IsAbs(xdg) {
			return "", errors.New("XDG_DATA_HOME debe ser una ruta absoluta")
		}
		return filepath.Join(xdg, "countersign"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		if err == nil {
			err = errors.New("HOME vacío")
		}
		return "", errors.New("no se pudo ubicar el directorio personal: " + err.Error())
	}
	return filepath.Join(home, ".local", "share", "countersign"), nil
}

func defaultSocketPath() (string, error) {
	dir, err := resolveRuntimeDir(Options{})
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "agente.sock"), nil
}

func typeCompatible(storedType, requestedType string) bool {
	if storedType == requestedType {
		return true
	}
	// A visible value may fill a hidden field; never the other way around.
	return storedType == typeText && requestedType == typeSecret
}

func validValueType(t string) bool {
	return t == typeSecret || t == typeText
}
