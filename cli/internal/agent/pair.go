package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"sync/atomic"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

// pairBusyWait is how long a new pairing waits for the previous one to end.
const pairBusyWait = 4 * time.Second

func startPublicPairing(ctx context.Context) (*pairing.Session, error) {
	url, err := worker.NormalizeURL(pairing.WorkerURL())
	if err != nil {
		return nil, err
	}
	client, err := worker.NewClient(url, worker.Options{})
	if err != nil {
		return nil, err
	}
	host, _ := os.Hostname()
	return pairing.Start(ctx, pairing.Options{URL: url, Client: client, Hostname: host})
}

func pairedPhone() (paired bool, phone string) {
	cfg, err := config.LoadConfig()
	if err != nil {
		return !errors.Is(err, config.ErrNotPaired), ""
	}
	return true, pairing.SafeDeviceName(cfg.PhoneName)
}

func pairFailureCode(err error) string {
	var pe *pairing.Error
	if !errors.As(err, &pe) {
		return "internal"
	}
	switch pe.Kind {
	case pairing.KindPaired:
		return "paired"
	case pairing.KindKeyring:
		return "keyring"
	case pairing.KindNetwork:
		return "network"
	case pairing.KindBusy:
		if pe.RetryAfter > 10*time.Minute {
			return "worker_full"
		}
		return "worker_busy"
	case pairing.KindExpired:
		return "expired"
	case pairing.KindVerification:
		return "verification"
	case pairing.KindDenied:
		return "denied"
	default:
		return "internal"
	}
}

// servePair runs one pairing for the desktop app over its own connection. The
// agent sends "pair" events and the app answers the "code" state with
// {"op":"pair_code","value":"123456"}. Closing the connection, or writing
// anything else, cancels the pairing and deletes the mailbox.
func (s *Server) servePair(parent context.Context, conn net.Conn, lines <-chan connLine) {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()

	// The reader never blocks, so it always notices that the app closed the
	// connection. A code nobody asked for cancels, like anything unexpected.
	codes := make(chan string, 1)
	var asking atomic.Bool
	go func() {
		defer cancel()
		for msg := range lines {
			var req rpcRequest
			err := msg.err
			if err == nil {
				err = json.Unmarshal(bytes.TrimSpace(msg.line), &req)
				zeroBytes(msg.line)
			}
			if err != nil || req.Op != "pair_code" || !asking.CompareAndSwap(true, false) {
				return
			}
			codes <- req.Value
		}
	}()

	if !s.lockPairing(ctx) {
		_ = writeResponse(conn, errorResponse("pair_busy"))
		return
	}
	defer s.pairMu.Unlock()
	if err := pairing.CheckAvailable(ctx); err != nil {
		_ = writeResponse(conn, errorResponse(pairFailureCode(err)))
		return
	}
	start := s.opts.StartPairing
	if start == nil {
		start = startPublicPairing
	}
	session, err := start(ctx)
	if err != nil {
		_ = writeResponse(conn, errorResponse(pairFailureCode(err)))
		return
	}
	// Deleting the mailbox comes before the last event, so the app can start
	// again as soon as it receives it.
	err = s.runPairing(ctx, conn, session, &asking, codes)
	if session.Close() != nil {
		s.wg.Add(1)
		go func() {
			defer s.wg.Done()
			retryClose(s.ctx, session)
		}()
	}
	if err != nil {
		_ = sendPairing(conn, PairingProgress{State: "failed", Reason: pairFailureCode(err)})
		return
	}
	// Values remembered for the previous phone no longer apply.
	s.mem.Clear()
	s.emitStatus()
	s.sync.kick(syncNow)
	_ = sendPairing(conn, PairingProgress{State: "done", Phone: session.PhoneName()})
}

// lockPairing waits a moment for the previous pairing, which may still be
// deleting its mailbox after the person canceled it.
func (s *Server) lockPairing(ctx context.Context) bool {
	for deadline := time.Now().Add(pairBusyWait); ; {
		if s.pairMu.TryLock() {
			return true
		}
		if ctx.Err() != nil || time.Now().After(deadline) {
			return false
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// retryClose keeps trying to delete a mailbox the Worker may have confirmed
// without this PC knowing it, for example after losing the connection.
func retryClose(ctx context.Context, session *pairing.Session) {
	for wait := 5 * time.Second; wait <= 5*time.Minute; wait *= 2 {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		if session.Close() == nil {
			return
		}
	}
}

func (s *Server) runPairing(ctx context.Context, conn net.Conn, session *pairing.Session, asking *atomic.Bool, codes <-chan string) error {
	if err := writeResponse(conn, rpcResponse{OK: true}); err != nil {
		return err
	}
	err := sendPairing(conn, PairingProgress{
		State:   "qr",
		URI:     session.URI(),
		Expires: session.Expires().UTC().Format(time.RFC3339),
	})
	if err != nil {
		return err
	}
	if err := session.WaitPhone(ctx); err != nil {
		return err
	}
	expired := time.NewTimer(time.Until(session.Expires()))
	defer expired.Stop()
	for left := pairing.MaxCodeAttempts; ; {
		asking.Store(true)
		if err := sendPairing(conn, PairingProgress{State: "code", Phone: session.PhoneName(), Left: left}); err != nil {
			return err
		}
		var code string
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-expired.C:
			return &pairing.Error{Kind: pairing.KindExpired, Msg: "El emparejamiento venció."}
		case code = <-codes:
		}
		matched, remaining, err := session.CheckCode(code)
		if err != nil {
			return err
		}
		if matched {
			return session.Finish(ctx)
		}
		left = remaining
	}
}

func sendPairing(conn net.Conn, progress PairingProgress) error {
	return writeEvent(conn, Event{Event: "pair", Pair: &progress})
}
