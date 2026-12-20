package agent

import (
	"context"
	"errors"
	"net/http"
	"sync"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

// Each sync is a call to the Worker, which is paid by whoever runs it: changes
// are grouped, opening the app does not repeat a recent sync and there is no
// periodic polling. The phone's changes are announced in the answers csign
// already receives.
const (
	defaultSyncDelay = 2 * time.Second
	syncStaleAfter   = time.Minute
	maxSyncRounds    = 60
)

// syncWaits is how long to wait between checks while the person accepts the
// sync on the phone, or after a failure. Then nothing more until the next cause.
var syncWaits = []time.Duration{5 * time.Second, 10 * time.Second, 20 * time.Second, 40 * time.Second, 80 * time.Second, 160 * time.Second, 320 * time.Second}

type syncCause int

const (
	syncIfStale syncCause = iota + 1 // the app came to the front
	syncSoon                         // the vault changed: more changes may follow
	syncNow                          // unlocked, asked by the person or announced
)

var errNotPaired = errors.New("sin emparejamiento")

type syncer struct {
	srv   *Server
	delay time.Duration
	waits []time.Duration
	kicks chan syncCause

	mu    sync.Mutex
	state string
	last  time.Time // last success
}

func newSyncer(s *Server) *syncer {
	delay := s.opts.SyncDelay
	if delay == 0 {
		delay = defaultSyncDelay
	}
	return &syncer{srv: s, delay: delay, waits: syncWaits, kicks: make(chan syncCause, 1)}
}

// kick asks for a sync without blocking. The most urgent cause wins.
func (y *syncer) kick(cause syncCause) {
	if y.delay < 0 {
		return
	}
	for {
		select {
		case y.kicks <- cause:
			return
		case old := <-y.kicks:
			cause = max(cause, old)
		}
	}
}

func (y *syncer) status() *SyncStatus {
	sum := y.srv.vault.syncSummary()
	y.mu.Lock()
	defer y.mu.Unlock()
	st := &SyncStatus{State: y.state, Pending: sum.pending}
	if st.State == "" || st.State == "ok" {
		st.State = "ok"
		if !sum.active {
			st.State = "waiting"
		}
	}
	return st
}

func (y *syncer) setState(state string) {
	y.mu.Lock()
	changed := y.state != state
	y.state = state
	y.mu.Unlock()
	if changed {
		y.srv.emitStatus()
	}
}

func (y *syncer) stale() bool {
	y.mu.Lock()
	defer y.mu.Unlock()
	return y.last.IsZero() || time.Since(y.last) >= syncStaleAfter
}

func (y *syncer) run(ctx context.Context) {
	attempt := 0
	timer := time.NewTimer(time.Hour)
	timer.Stop()
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case cause := <-y.kicks:
			if cause == syncIfStale && !y.stale() {
				continue
			}
			attempt = 0
			if cause == syncSoon {
				if !sleepCtx(ctx, y.delay) {
					return
				}
				select { // the changes made meanwhile go in this same call
				case <-y.kicks:
				default:
				}
			}
		case <-timer.C:
		}
		if !y.srv.vault.IsOpen() {
			continue
		}
		timer.Stop()
		y.setState("syncing")
		err := y.exchange(ctx)
		if ctx.Err() != nil {
			return
		}
		switch {
		case err == nil:
			y.mu.Lock()
			y.last = time.Now()
			y.mu.Unlock()
			y.setState("ok")
		case errors.Is(err, errNotPaired), errors.Is(err, ErrUnavailable):
			y.setState("")
			continue
		case !retryableSync(err):
			y.setState("error")
			continue
		default:
			y.setState("error")
		}
		if (err != nil || !y.srv.vault.syncSummary().active) && attempt < len(y.waits) {
			timer.Reset(y.waits[attempt])
			attempt++
		}
	}
}

// retryableSync tells whether trying again may help: not when the Worker
// refuses the token or does not know about syncing.
func retryableSync(err error) bool {
	var api *worker.APIError
	return !errors.As(err, &api) || api.Status >= 500 || api.Status == http.StatusTooManyRequests
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(d):
		return true
	}
}

// exchange sends what the phone is missing and applies what it left.
func (y *syncer) exchange(ctx context.Context) error {
	cfg, err := config.LoadConfig()
	if err != nil {
		return errNotPaired
	}
	ident, err := config.LoadIdentity(cfg)
	if err != nil {
		return err
	}
	defer clear(ident.Root)
	defer clear(ident.PCSig)
	client, err := worker.NewClient(cfg.URL, worker.Options{})
	if err != nil {
		return err
	}
	defer client.CloseIdleConnections()

	// seen also confirms what could not be verified, so that the Worker does
	// not keep returning it. It is never saved: only verified batches move Ack.
	var seen int64
	received := true // the first call always asks
	for range maxSyncRounds {
		var (
			ops     []protocol.SyncOp
			message *protocol.SyncMessage
			ack     int64
		)
		err := y.srv.vault.update(func(d *vaultData) error {
			fresh := d.Sync == nil || d.Sync.Mailbox != cfg.Mailbox
			if err := d.startSync(cfg.Mailbox); err != nil {
				return err
			}
			ack = d.Sync.Ack
			before := d.summary()
			out, ok := d.outgoing()
			if !ok {
				if !fresh && before == d.summary() {
					return errUnchanged
				}
				return nil
			}
			ops = out
			// The number is saved before sending, so that it is never reused.
			d.Sync.Seq = d.Sync.nextSeq(y.srv.now())
			m, err := protocol.SealSyncPC(ident.Keys, ident.PCSig, cfg.Mailbox, d.Sync.Seq, d.Sync.Ack,
				d.Sync.key().PublicKey().Bytes(), d.Sync.Phone, ops)
			message = &m
			return err
		})
		if err != nil {
			return err
		}
		if message == nil && !received {
			return nil
		}
		waiting, err := client.Sync(ctx, ident.PCToken, cfg.Mailbox, max(ack, seen), message)
		if err != nil {
			return err
		}
		received = len(waiting) > 0
		if message == nil && !received {
			return nil
		}
		applied := false
		err = y.srv.vault.update(func(d *vaultData) error {
			if d.Sync == nil || d.Sync.Mailbox != cfg.Mailbox {
				return ErrUnavailable
			}
			before := d.Sync.Ack
			if message != nil {
				d.delivered(message.Seq, ops)
			}
			for _, m := range waiting {
				seen = max(seen, m.Seq)
				if d.receive(ident.Keys, ident.PhoneSPKI, m) {
					applied = true
				}
			}
			if message == nil && before == d.Sync.Ack {
				return errUnchanged
			}
			return nil
		})
		if err != nil {
			return err
		}
		if applied {
			y.srv.emitStatus()
		}
	}
	return errors.New("demasiados cambios en una sola sincronización")
}
