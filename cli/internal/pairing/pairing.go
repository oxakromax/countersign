// Package pairing links this PC with a phone. The terminal command and the
// local agent (for the desktop app) share it, so both follow the same steps:
// Start shows the QR content, WaitPhone verifies the phone's offer, CheckCode
// compares the code typed by the person and Finish stores the keys.
package pairing

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"
	"unicode"

	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/protocol"
	"github.com/oxakromax/countersign/cli/internal/worker"
)

const (
	// DefaultURL is the public Worker used when no other URL is given.
	DefaultURL = "https://countersign.slimes.dev"
	// MaxCodeAttempts is how many times the code may be typed.
	MaxCodeAttempts = 3

	maxDuration = 5 * time.Minute
)

// Kind classifies a failure so each caller can map it to an exit code or text.
type Kind int

const (
	// KindLocal is a failure on this PC, such as the random source or the disk.
	KindLocal Kind = iota + 1
	// KindPaired means there already is a pairing (or a damaged one).
	KindPaired
	// KindKeyring means the system keyring cannot be used.
	KindKeyring
	// KindNetwork means the Worker failed or refused the operation.
	KindNetwork
	// KindBusy means the Worker asked to wait before creating another mailbox.
	KindBusy
	// KindExpired means the five minutes of the pairing ended.
	KindExpired
	// KindVerification means something received did not pass verification.
	KindVerification
	// KindDenied means the code was wrong too many times.
	KindDenied
)

// Error is a pairing failure with a text for people. It never carries secrets.
type Error struct {
	Kind Kind
	Msg  string
}

func (e *Error) Error() string { return e.Msg }

func fail(kind Kind, msg string) error { return &Error{Kind: kind, Msg: msg} }

var errExpired = fail(KindExpired, "El emparejamiento venció.")

// Payload is the JSON inside the QR code.
type Payload struct {
	V int    `json:"v"`
	U string `json:"u"`
	M string `json:"m"`
	K string `json:"k"`
	C string `json:"c"`
}

// Options configures one pairing. Client is required.
type Options struct {
	// URL is the normalized Worker URL shown to the phone in the QR.
	URL string
	// Client talks to that same Worker.
	Client *worker.Client
	// Hostname is the raw name of this PC.
	Hostname string
	// Now returns the current time. Nil uses time.Now.
	Now func() time.Time
	// PollInterval is the wait between queries for the phone's offer.
	PollInterval time.Duration
}

// Session is one pairing in progress. It is not safe for concurrent use.
// Close must always be called: it deletes the mailbox unless Finish succeeded.
type Session struct {
	opts     Options
	mailbox  string
	pcPub    ed25519.PublicKey
	pcPriv   ed25519.PrivateKey
	pcName   string
	pcToken  string
	pair     *protocol.PCPairing
	uri      string
	deadline time.Time
	remote   bool // the mailbox may exist in the Worker

	offer    *protocol.PairOffer
	paired   protocol.Paired
	attempts int
	matched  bool
}

// CheckAvailable reports whether this PC can be paired now: it has no pairing
// and its keyring answers.
func CheckAvailable() error {
	if err := checkUnpaired(); err != nil {
		return err
	}
	if err := config.CheckKeyring(); err != nil {
		return fail(KindKeyring, "El llavero no está disponible; no se puede emparejar sin él.")
	}
	return nil
}

func checkUnpaired() error {
	_, err := config.LoadConfig()
	switch {
	case err == nil:
		return fail(KindPaired, "Ya hay un emparejamiento; usa 'csign desemparejar' antes de volver a emparejar.")
	case !errors.Is(err, config.ErrNotPaired):
		return fail(KindPaired, "Ya hay una configuración de emparejamiento; usa 'csign desemparejar'.")
	}
	return nil
}

// Start creates the keys and the mailbox. On error there is nothing to close.
func Start(ctx context.Context, opts Options) (*Session, error) {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.PollInterval <= 0 {
		opts.PollInterval = 2 * time.Second
	}
	s := &Session{opts: opts, mailbox: protocol.NewID(), pcName: DeviceName(opts.Hostname)}
	if err := s.start(ctx); err != nil {
		_ = s.Close()
		return nil, err
	}
	return s, nil
}

func (s *Session) start(ctx context.Context) error {
	var err error
	if s.pcPub, s.pcPriv, err = ed25519.GenerateKey(rand.Reader); err != nil {
		return fail(KindLocal, "No se pudo generar la clave del PC.")
	}
	token := make([]byte, 32)
	if _, err := io.ReadFull(rand.Reader, token); err != nil {
		return fail(KindLocal, "No se pudo generar el token del PC.")
	}
	s.pcToken = protocol.B64(token)
	clear(token)
	if s.pair, err = protocol.NewPCPairing(s.mailbox, s.pcPub, s.pcName); err != nil {
		return fail(KindLocal, "No se pudo preparar el emparejamiento.")
	}
	_, pairToken, err := protocol.DerivePairKeys(s.pair.Secret(), s.mailbox)
	if err != nil {
		return fail(KindLocal, "No se pudieron derivar las claves de emparejamiento.")
	}
	raw, err := json.Marshal(Payload{
		V: 1,
		U: s.opts.URL,
		M: s.mailbox,
		K: protocol.B64(s.pair.Secret()),
		C: protocol.B64(s.pair.Commit()),
	})
	if err != nil {
		return fail(KindLocal, "No se pudo construir el código QR.")
	}
	s.uri = "countersign://pair?d=" + protocol.B64(raw)
	clear(raw)

	expiresAt, err := s.opts.Client.CreateMailbox(ctx, s.mailbox, protocol.TokenHash(s.pcToken), protocol.TokenHash(pairToken))
	if err != nil {
		var apiErr *worker.APIError
		if !errors.As(err, &apiErr) {
			// Without an answer the mailbox may have been created anyway.
			s.remote = true
			return fail(KindNetwork, "No se pudo crear el buzón en el Worker.")
		}
		if apiErr.Status == http.StatusTooManyRequests {
			return fail(KindBusy, "Se crearon demasiados emparejamientos seguidos; espera un minuto y vuelve a intentarlo.")
		}
		return fail(KindNetwork, "No se pudo crear el buzón en el Worker.")
	}
	s.remote = true
	s.deadline = s.opts.Now().Add(maxDuration)
	if server := time.Unix(expiresAt, 0); server.Before(s.deadline) {
		s.deadline = server
	}
	return nil
}

// URI is the content of the QR code. It carries the pairing secret: show it
// only to the person in front of this PC.
func (s *Session) URI() string { return s.uri }

// Expires is when the pairing ends.
func (s *Session) Expires() time.Time { return s.deadline }

// Mailbox is the public mailbox ID.
func (s *Session) Mailbox() string { return s.mailbox }

// PhoneName is the name announced by the phone, safe to display.
func (s *Session) PhoneName() string {
	if s.offer == nil {
		return ""
	}
	return SafeDeviceName(s.offer.Name)
}

// WaitPhone blocks until the phone answers the QR, verifies its offer and
// publishes the reveal, after which the phone shows its code.
func (s *Session) WaitPhone(ctx context.Context) error {
	for s.offer == nil {
		if !s.opts.Now().Before(s.deadline) {
			return errExpired
		}
		offer, pending, err := s.opts.Client.GetPairing(ctx, s.pcToken, s.mailbox)
		wait := s.opts.PollInterval
		if err != nil {
			var apiErr *worker.APIError
			switch {
			case errors.Is(err, worker.ErrBadPayload):
				return fail(KindVerification, "El emparejamiento recibido no se pudo verificar.")
			case !errors.As(err, &apiErr):
				return fail(KindNetwork, "No se pudo consultar el emparejamiento en el Worker.")
			case apiErr.Status == http.StatusTooManyRequests:
				pending = true
				if apiErr.RetryAfter > 0 {
					wait = apiErr.RetryAfter
				}
			default:
				return apiFailure(apiErr, "El Worker respondió con un error al consultar el emparejamiento.")
			}
		}
		if pending {
			if err := sleep(ctx, min(wait, s.deadline.Sub(s.opts.Now()))); err != nil {
				return fail(KindNetwork, "No se pudo esperar el emparejamiento.")
			}
			continue
		}
		paired, err := s.pair.Accept(*offer)
		if err != nil {
			return fail(KindVerification, "La oferta de emparejamiento no pasó la verificación; se borró el buzón.")
		}
		s.paired = paired
		s.offer = offer
		clear(s.pair.Secret())
		s.uri = ""
	}
	reveal, err := s.pair.Reveal()
	if err != nil {
		return fail(KindVerification, "No se pudo publicar la revelación del emparejamiento.")
	}
	if err := s.opts.Client.RevealPairing(ctx, s.pcToken, s.mailbox, reveal); err != nil {
		var apiErr *worker.APIError
		if errors.As(err, &apiErr) {
			return apiFailure(apiErr, "No se pudo publicar la revelación en el Worker.")
		}
		return fail(KindNetwork, "No se pudo publicar la revelación en el Worker.")
	}
	return nil
}

// CheckCode compares the code typed by the person with the expected one. After
// MaxCodeAttempts wrong codes it returns an error and the session is useless.
func (s *Session) CheckCode(code string) (matched bool, left int, err error) {
	if s.offer == nil || s.attempts >= MaxCodeAttempts {
		return false, 0, fail(KindDenied, "Código incorrecto tres veces; se borró el buzón.")
	}
	if !s.opts.Now().Before(s.deadline) {
		return false, 0, errExpired
	}
	s.attempts++
	if codeMatches(code, s.paired.SAS) {
		s.matched = true
		return true, 0, nil
	}
	if s.attempts >= MaxCodeAttempts {
		return false, 0, fail(KindDenied, "Código incorrecto tres veces; se borró el buzón.")
	}
	return false, MaxCodeAttempts - s.attempts, nil
}

// Finish confirms the pairing in the Worker and stores it on this PC. It fails
// unless CheckCode matched before.
func (s *Session) Finish(ctx context.Context) error {
	if !s.matched {
		return fail(KindDenied, "Falta comprobar el código del celular.")
	}
	keys, err := protocol.DeriveKeys(s.paired.Root, s.mailbox)
	if err != nil {
		return fail(KindVerification, "No se pudieron derivar las claves de emparejamiento.")
	}
	defer clear(keys.Meta)
	defer clear(keys.Mac)
	spki, err := protocol.UnB64(s.offer.SPKI)
	if err != nil {
		return fail(KindVerification, "La clave pública del celular no es válida.")
	}
	// The terminal and the desktop app may have been pairing at the same time.
	if err := checkUnpaired(); err != nil {
		return err
	}
	if err := s.opts.Client.ConfirmPairing(ctx, s.pcToken, s.mailbox, protocol.TokenHash(keys.PhoneToken)); err != nil {
		var apiErr *worker.APIError
		if errors.As(err, &apiErr) && apiErr.Status == http.StatusGone {
			return errExpired
		}
		return fail(KindNetwork, "No se pudo confirmar el emparejamiento en el Worker.")
	}
	if ctx.Err() != nil {
		return fail(KindLocal, "Emparejamiento cancelado; se borró el buzón.")
	}
	if err := config.SaveSecrets(s.paired.Root, s.pcPriv.Seed(), s.pcToken); err != nil {
		return fail(KindKeyring, "No se pudieron guardar los secretos en el llavero.")
	}
	if err := config.SaveConfig(config.Config{
		Version:   1,
		URL:       s.opts.URL,
		Mailbox:   s.mailbox,
		PCPub:     protocol.B64(s.pcPub),
		PCName:    s.pcName,
		PhoneName: s.offer.Name,
		PhoneSPKI: protocol.B64(spki),
	}); err != nil {
		_ = config.DeleteSecrets()
		return fail(KindLocal, "No se pudo guardar la configuración local.")
	}
	s.remote = false
	return nil
}

// Close wipes the keys in memory and, unless Finish succeeded, deletes the
// mailbox. The error only means the mailbox may still be in the Worker, where
// it expires by itself.
func (s *Session) Close() error {
	clear(s.pcPriv)
	clear(s.paired.Root)
	if s.pair != nil {
		clear(s.pair.Secret())
	}
	s.uri = ""
	if !s.remote {
		return nil
	}
	s.remote = false
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return s.opts.Client.DeleteMailbox(ctx, s.pcToken, s.mailbox)
}

func apiFailure(err *worker.APIError, msg string) error {
	switch err.Status {
	case http.StatusGone:
		return errExpired
	case http.StatusUnauthorized:
		return fail(KindNetwork, "El Worker rechazó el token del buzón.")
	}
	return fail(KindNetwork, msg)
}

func sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(max(d, 0))
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// DeviceName turns the raw host name into a valid device name.
func DeviceName(name string) string {
	var b strings.Builder
	count := 0
	for _, r := range name {
		if !unicode.IsPrint(r) {
			continue
		}
		if count >= 64 {
			break
		}
		b.WriteRune(r)
		count++
	}
	out := strings.TrimSpace(b.String())
	if out == "" || !protocol.ValidDeviceName(out) {
		return "PC"
	}
	return out
}

// SafeDeviceName returns name only if it is a valid device name.
func SafeDeviceName(name string) string {
	if protocol.ValidDeviceName(name) {
		return name
	}
	return "(nombre inválido)"
}

func normalizeCode(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return r
	}, s)
}

func codeMatches(input, sas string) bool {
	inHash := sha256.Sum256([]byte(normalizeCode(input)))
	sasHash := sha256.Sum256([]byte(sas))
	return subtle.ConstantTimeCompare(inHash[:], sasHash[:]) == 1
}
