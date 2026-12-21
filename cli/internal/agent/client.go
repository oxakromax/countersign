package agent

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"syscall"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

// Client talks to the local agent over its private Unix socket. It is safe to
// use from multiple goroutines: every call uses its own connection.
type Client struct {
	path string
}

// Dial checks that an agent is answering on the socket and returns a client.
func Dial(ctx context.Context) (*Client, error) {
	path, err := defaultSocketPath()
	if err != nil {
		return nil, err
	}
	c := &Client{path: path}
	var resp rpcResponse
	if err := c.call(ctx, rpcRequest{Op: "ping"}, &resp); err != nil {
		return nil, err
	}
	return c, nil
}

func errorFromCode(code string) error {
	switch code {
	case "invalid_pin":
		return ErrInvalidPIN
	case "invalid":
		return ErrInvalid
	case "wrong_pin":
		return ErrWrongPIN
	case "rate_limited":
		return ErrRateLimited
	case "no_vault":
		return ErrNoVault
	case "vault_exists":
		return ErrVaultExists
	case "entry_exists":
		return ErrEntryExists
	case "not_found":
		return ErrNotFound
	case "expired":
		return ErrExpired
	case "vault_permissions":
		return ErrVaultPermissions
	case "corrupt":
		return ErrCorruptVault
	case "unavailable":
		return ErrUnavailable
	case "too_many":
		return ErrTooMany
	case "too_large":
		return ErrInvalid
	default:
		return errors.New("error interno del agente")
	}
}

func (c *Client) call(ctx context.Context, req rpcRequest, out *rpcResponse) error {
	conn, err := (&net.Dialer{}).DialContext(ctx, "unix", c.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOENT) || errors.Is(err, syscall.ECONNREFUSED) {
			return ErrNotRunning
		}
		return fmt.Errorf("no se pudo conectar con el agente: %w", err)
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() {
		_ = conn.Close()
	})
	defer stop()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	} else if req.Op != "approve_local" {
		_ = conn.SetDeadline(time.Now().Add(callTimeout))
	}
	raw, err := json.Marshal(req)
	if err != nil {
		return ErrInvalid
	}
	raw = append(raw, '\n')
	defer zeroBytes(raw)
	if _, err := conn.Write(raw); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("no se pudo enviar la solicitud al agente: %w", err)
	}
	reader := bufio.NewReader(io.LimitReader(conn, maxMessageBytes+1))
	line, err := reader.ReadBytes('\n')
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if errors.Is(err, io.EOF) && len(line) > 0 {
			// Parse the line below.
		} else {
			return fmt.Errorf("no se pudo leer la respuesta del agente: %w", err)
		}
	}
	if len(line) == 0 {
		return errors.New("respuesta vacía del agente")
	}
	var resp rpcResponse
	if err := json.Unmarshal(line, &resp); err != nil {
		return errors.New("respuesta inválida del agente")
	}
	if !resp.OK {
		return errorFromCode(resp.Error)
	}
	*out = resp
	return nil
}

// Lookup asks for the remembered values of all inputs. found is false if any
// input is missing, expired or has an incompatible type.
func (c *Client) Lookup(ctx context.Context, mailbox string, inputs []protocol.Input) ([]string, bool, error) {
	var resp rpcResponse
	if err := c.call(ctx, rpcRequest{Op: "lookup", Mailbox: mailbox, Inputs: inputs}, &resp); err != nil {
		return nil, false, err
	}
	if !resp.Found {
		return nil, false, nil
	}
	if len(resp.Values) != len(inputs) {
		return nil, false, errors.New("respuesta inválida del agente")
	}
	return resp.Values, true, nil
}

// Remember stores the values of inputs that have Saved set in agent memory.
func (c *Client) Remember(ctx context.Context, mailbox string, inputs []protocol.Input, values []string, expires time.Time) error {
	req := rpcRequest{
		Op:        "remember",
		Mailbox:   mailbox,
		Inputs:    inputs,
		Values:    values,
		ExpiresAt: expires.UnixNano(),
	}
	var resp rpcResponse
	return c.call(ctx, req, &resp)
}

// Forget removes all remembered values, or only those of mailbox when non-empty.
func (c *Client) Forget(ctx context.Context, mailbox string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "forget", Mailbox: mailbox}, &resp)
}

// Unlock opens the desktop vault with the PIN.
func (c *Client) Unlock(ctx context.Context, pin string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "unlock", Pin: pin}, &resp)
}

// Lock closes the desktop vault and forgets its derived key.
func (c *Client) Lock(ctx context.Context) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "lock"}, &resp)
}

// Status returns the non-secret agent status.
func (c *Client) Status(ctx context.Context) (Status, error) {
	var resp rpcResponse
	if err := c.call(ctx, rpcRequest{Op: "status"}, &resp); err != nil {
		return Status{}, err
	}
	if resp.Status == nil {
		return Status{}, errors.New("respuesta inválida del agente")
	}
	return *resp.Status, nil
}

// ApproveLocal asks the long-lived agent to show the local approval window.
func (c *Client) ApproveLocal(ctx context.Context, req LocalRequest) (LocalDecision, error) {
	var resp rpcResponse
	if err := c.call(ctx, rpcRequest{Op: "approve_local", Local: &req}, &resp); err != nil {
		return LocalDecision{}, err
	}
	if resp.Decision == nil {
		return LocalDecision{}, errors.New("respuesta inválida del agente")
	}
	if resp.Decision.Approved && len(resp.Decision.Values) != len(req.Inputs) {
		return LocalDecision{}, errors.New("respuesta inválida del agente")
	}
	return *resp.Decision, nil
}

// CreateVault creates the encrypted vault file (it stays closed afterwards).
func (c *Client) CreateVault(ctx context.Context, pin string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "vault_create", Pin: pin}, &resp)
}

// AddVaultEntry adds a named value to the open vault.
func (c *Client) AddVaultEntry(ctx context.Context, name, typ, value string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "vault_add", Name: name, Type: typ, Value: value}, &resp)
}

// RemoveVaultEntries removes named values from the open vault, all or none.
func (c *Client) RemoveVaultEntries(ctx context.Context, names []string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "vault_remove", Names: names}, &resp)
}

// SendVaultEntries sends named values to the phone again.
func (c *Client) SendVaultEntries(ctx context.Context, names []string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "vault_send", Names: names}, &resp)
}

// Sync asks the agent to exchange vault changes with the phone now.
func (c *Client) Sync(ctx context.Context) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "sync"}, &resp)
}

// ListVault lists only names and types of the open vault.
func (c *Client) ListVault(ctx context.Context) ([]VaultEntry, error) {
	var resp rpcResponse
	if err := c.call(ctx, rpcRequest{Op: "vault_list"}, &resp); err != nil {
		return nil, err
	}
	return resp.Entries, nil
}

// Catalog returns the list of credentials the phone said it has, without
// values. Requires an open vault: it is kept inside it.
func (c *Client) Catalog(ctx context.Context) (PhoneCatalog, error) {
	var resp rpcResponse
	if err := c.call(ctx, rpcRequest{Op: "catalog"}, &resp); err != nil {
		return PhoneCatalog{}, err
	}
	if resp.Catalog == nil {
		return PhoneCatalog{}, errors.New("respuesta inválida del agente")
	}
	return *resp.Catalog, nil
}

// Watch opens a long-lived watch connection for the desktop app. The returned
// channel receives status, pending, resolved and ping events, and is closed
// when ctx is canceled or the connection ends. The connection has no call
// timeout.
func (c *Client) Watch(ctx context.Context) (<-chan Event, error) {
	conn, err := (&net.Dialer{}).DialContext(ctx, "unix", c.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOENT) || errors.Is(err, syscall.ECONNREFUSED) {
			return nil, ErrNotRunning
		}
		return nil, fmt.Errorf("no se pudo conectar con el agente: %w", err)
	}
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	raw := []byte(`{"op":"watch"}` + "\n")
	_ = conn.SetWriteDeadline(time.Now().Add(callTimeout))
	if _, err := conn.Write(raw); err != nil {
		stop()
		_ = conn.Close()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, fmt.Errorf("no se pudo iniciar la conexión de eventos: %w", err)
	}
	reader := bufio.NewReader(conn)
	line, err := reader.ReadBytes('\n')
	if err != nil {
		stop()
		_ = conn.Close()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, errors.New("no se pudo leer la respuesta del agente")
	}
	var resp rpcResponse
	if err := json.Unmarshal(line, &resp); err != nil {
		stop()
		_ = conn.Close()
		return nil, errors.New("respuesta inválida del agente")
	}
	if !resp.OK {
		stop()
		_ = conn.Close()
		return nil, errorFromCode(resp.Error)
	}
	_ = conn.SetWriteDeadline(time.Time{})
	out := make(chan Event, 32)
	go func() {
		defer close(out)
		defer stop()
		defer conn.Close()
		// Continue reading from the same buffered reader so any event bytes
		// already buffered behind the initial response are not lost.
		scanner := bufio.NewScanner(reader)
		scanner.Buffer(make([]byte, 64*1024), maxMessageBytes)
		for scanner.Scan() {
			line := bytes.TrimSpace(scanner.Bytes())
			if len(line) == 0 {
				continue
			}
			var ev Event
			if err := json.Unmarshal(line, &ev); err != nil {
				return
			}
			select {
			case out <- ev:
			case <-ctx.Done():
				return
			}
		}
	}()
	return out, nil
}

// GUIDecide sends the desktop app's decision for a pending local request.
// When approved is true, values must have one entry per input; fromVault
// inputs send "" and are filled by the agent from the open vault.
func (c *Client) GUIDecide(ctx context.Context, id string, approved bool, values []string) error {
	var resp rpcResponse
	return c.call(ctx, rpcRequest{Op: "gui_decide", ID: id, Approved: &approved, Values: values}, &resp)
}
