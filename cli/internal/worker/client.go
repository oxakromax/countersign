// Package worker implements the HTTP client for the countersign Worker API.
// It enforces HTTPS (except loopback), refuses redirects, bounds timeouts and
// response sizes, and retries with increasing backoff only safe GET requests.
package worker

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

const (
	maxResponseBody = 64 * 1024
	defaultLongWait = 25
)

var (
	// ErrNetwork wraps transport failures and server failures that prevent a valid exchange.
	ErrNetwork = errors.New("fallo de red o del servidor")
	// ErrBadPayload means the Worker returned a 2xx response that could not be parsed.
	ErrBadPayload = errors.New("respuesta del Worker inválida")
)

// APIError is a non-success HTTP status returned by the Worker.
type APIError struct {
	Status     int
	Code       string
	RetryAfter time.Duration
}

func (e *APIError) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("el Worker respondió HTTP %d (%s)", e.Status, e.Code)
	}
	return fmt.Sprintf("el Worker respondió HTTP %d", e.Status)
}

// Options tunes timeouts and retries. Zero values select defaults.
type Options struct {
	RetryAttempts   int
	RetryBase       time.Duration
	RequestTimeout  time.Duration
	LongPollTimeout time.Duration
	LongPollWait    int
	DeleteTimeout   time.Duration
	Sleep           func(context.Context, time.Duration) error
}

func (o Options) withDefaults() Options {
	if o.RetryAttempts <= 0 {
		o.RetryAttempts = 4
	}
	if o.RetryBase <= 0 {
		o.RetryBase = 200 * time.Millisecond
	}
	if o.RequestTimeout <= 0 {
		o.RequestTimeout = 10 * time.Second
	}
	if o.LongPollTimeout <= 0 {
		o.LongPollTimeout = 35 * time.Second
	}
	if o.LongPollWait < 0 {
		o.LongPollWait = defaultLongWait
	}
	if o.LongPollWait == 0 {
		o.LongPollWait = defaultLongWait
	}
	if o.LongPollWait > 25 {
		o.LongPollWait = 25
	}
	if o.DeleteTimeout <= 0 {
		o.DeleteTimeout = 5 * time.Second
	}
	return o
}

// Client is a Worker API client bound to one base URL.
type Client struct {
	base        *url.URL
	http        *http.Client
	opts        Options
	longTimeout time.Duration
}

// NormalizeURL validates the Worker URL and returns a canonical form without a
// trailing slash. HTTPS is required except for localhost and loopback IPs.
func NormalizeURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", errors.New("la URL del Worker está vacía")
	}
	u, err := url.Parse(raw)
	if err != nil {
		return "", errors.New("la URL del Worker no es válida")
	}
	if u.Opaque != "" || u.Host == "" || u.Hostname() == "" {
		return "", errors.New("la URL del Worker no es válida")
	}
	if u.User != nil {
		return "", errors.New("la URL del Worker no puede incluir credenciales")
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("la URL del Worker no puede incluir consulta ni fragmento")
	}
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	switch scheme {
	case "https":
	case "http":
		if host != "localhost" && host != "127.0.0.1" && host != "::1" {
			return "", errors.New("la URL del Worker debe usar https (solo localhost admite http)")
		}
	default:
		return "", errors.New("la URL del Worker debe usar https")
	}
	u.Scheme = scheme
	u.Host = strings.ToLower(u.Host)
	u.Path = strings.TrimRight(u.Path, "/")
	u.RawPath = ""
	return u.String(), nil
}

// NewClient creates a client for the Worker at rawURL.
func NewClient(rawURL string, opts Options) (*Client, error) {
	norm, err := NormalizeURL(rawURL)
	if err != nil {
		return nil, err
	}
	u, err := url.Parse(norm)
	if err != nil {
		return nil, errors.New("la URL del Worker no es válida")
	}
	opts = opts.withDefaults()
	transport := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   5 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		// HTTP/2 debugging (GODEBUG=http2debug=1) can dump request headers,
		// including bearer tokens. Use HTTP/1.1 only.
		ForceAttemptHTTP2:     false,
		TLSNextProto:          make(map[string]func(string, *tls.Conn) http.RoundTripper),
		MaxIdleConns:          4,
		IdleConnTimeout:       30 * time.Second,
		TLSHandshakeTimeout:   5 * time.Second,
		ExpectContinueTimeout: time.Second,
	}
	hc := &http.Client{
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	return &Client{base: u, http: hc, opts: opts, longTimeout: opts.LongPollTimeout}, nil
}

// CloseIdleConnections releases idle HTTP connections.
func (c *Client) CloseIdleConnections() { c.http.CloseIdleConnections() }

func (c *Client) buildURL(path, query string) *url.URL {
	u := *c.base
	u.Path = strings.TrimRight(c.base.Path, "/") + path
	u.RawPath = ""
	u.RawQuery = query
	return &u
}

func parseErrorCode(body []byte) string {
	var e struct {
		Error string `json:"error"`
	}
	if json.Unmarshal(body, &e) != nil {
		return ""
	}
	code := e.Error
	if len(code) > 64 {
		return ""
	}
	for _, r := range code {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '_' || r == '-') {
			return ""
		}
	}
	return code
}

func apiError(status int, body []byte, retryAfter time.Duration) error {
	return &APIError{Status: status, Code: parseErrorCode(body), RetryAfter: retryAfter}
}

func parseRetryAfter(value string, now time.Time) time.Duration {
	value = strings.TrimSpace(value)
	if value == "" {
		return 0
	}
	if secs, err := strconv.Atoi(value); err == nil {
		if secs <= 0 {
			return 0
		}
		return time.Duration(secs) * time.Second
	}
	if t, err := http.ParseTime(value); err == nil {
		d := t.Sub(now)
		if d > 0 {
			return d
		}
	}
	return 0
}

func isRetryableStatus(status int) bool {
	switch status {
	case http.StatusTooManyRequests, http.StatusInternalServerError, http.StatusBadGateway,
		http.StatusServiceUnavailable, http.StatusGatewayTimeout:
		return true
	}
	return false
}

func (c *Client) sleep(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
			return nil
		}
	}
	if c.opts.Sleep != nil {
		return c.opts.Sleep(ctx, d)
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

func (c *Client) backoff(attempt int) time.Duration {
	d := c.opts.RetryBase
	for i := 0; i < attempt; i++ {
		if d > 30*time.Second {
			return 30 * time.Second
		}
		d *= 2
	}
	if d > 30*time.Second {
		return 30 * time.Second
	}
	return d
}

func (c *Client) do(ctx context.Context, method, path, query, token string, body []byte, timeout time.Duration, retry bool) (int, []byte, time.Duration, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	attempts := 1
	if retry {
		attempts = c.opts.RetryAttempts
		if attempts < 1 {
			attempts = 1
		}
	}
	var lastErr error
	for attempt := 0; attempt < attempts; attempt++ {
		if err := ctx.Err(); err != nil {
			return 0, nil, 0, err
		}
		attemptCtx, cancel := context.WithTimeout(ctx, timeout)
		u := c.buildURL(path, query)
		var rdr io.Reader
		if body != nil {
			rdr = bytes.NewReader(body)
		}
		req, err := http.NewRequestWithContext(attemptCtx, method, u.String(), rdr)
		if err != nil {
			cancel()
			return 0, nil, 0, fmt.Errorf("%w: no se pudo preparar la petición", ErrNetwork)
		}
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		resp, err := c.http.Do(req)
		if err != nil {
			timedOut := attemptCtx.Err() == context.DeadlineExceeded
			cancel()
			if ctx.Err() != nil {
				return 0, nil, 0, ctx.Err()
			}
			lastErr = fmt.Errorf("%w: %v", ErrNetwork, err)
			if retry && !timedOut && attempt+1 < attempts {
				if serr := c.sleep(ctx, c.backoff(attempt)); serr != nil {
					return 0, nil, 0, serr
				}
				continue
			}
			return 0, nil, 0, lastErr
		}
		data, readErr := io.ReadAll(io.LimitReader(resp.Body, maxResponseBody+1))
		retryAfter := parseRetryAfter(resp.Header.Get("Retry-After"), time.Now())
		closeErr := resp.Body.Close()
		status := resp.StatusCode
		cancel()
		if ctx.Err() != nil {
			return 0, nil, 0, ctx.Err()
		}
		if readErr != nil {
			lastErr = fmt.Errorf("%w: error leyendo respuesta", ErrNetwork)
			if retry && attempt+1 < attempts {
				if serr := c.sleep(ctx, c.backoff(attempt)); serr != nil {
					return 0, nil, 0, serr
				}
				continue
			}
			return 0, nil, 0, lastErr
		}
		if len(data) > maxResponseBody {
			return 0, nil, 0, fmt.Errorf("%w: respuesta del Worker demasiado grande", ErrNetwork)
		}
		if closeErr != nil {
			return 0, nil, 0, fmt.Errorf("%w: error cerrando respuesta", ErrNetwork)
		}
		if retry && status != http.StatusTooManyRequests && isRetryableStatus(status) && attempt+1 < attempts {
			lastErr = apiError(status, data, retryAfter)
			if serr := c.sleep(ctx, c.backoff(attempt)); serr != nil {
				return 0, nil, 0, serr
			}
			continue
		}
		return status, data, retryAfter, nil
	}
	if lastErr == nil {
		lastErr = ErrNetwork
	}
	return 0, nil, 0, lastErr
}

// CreateMailbox creates a mailbox. It needs no credential: the Worker limits
// how many can be created instead.
func (c *Client) CreateMailbox(ctx context.Context, mailbox, pcTokenHash, pairTokenHash string) (int64, error) {
	body, err := json.Marshal(struct {
		Mailbox       string `json:"mailbox"`
		PCTokenHash   string `json:"pcTokenHash"`
		PairTokenHash string `json:"pairTokenHash"`
	}{mailbox, pcTokenHash, pairTokenHash})
	if err != nil {
		return 0, err
	}
	status, data, retryAfter, err := c.do(ctx, http.MethodPost, "/v1/mailboxes", "", "", body, c.opts.RequestTimeout, false)
	if err != nil {
		return 0, err
	}
	if status != http.StatusCreated {
		return 0, apiError(status, data, retryAfter)
	}
	var out struct {
		PairingExpiresAt int64 `json:"pairingExpiresAt"`
	}
	if json.Unmarshal(data, &out) != nil || out.PairingExpiresAt <= 0 {
		return 0, fmt.Errorf("%w: creación de buzón", ErrBadPayload)
	}
	return out.PairingExpiresAt, nil
}

// GetPairing polls the phone's pairing offer. pending is true on 404.
func (c *Client) GetPairing(ctx context.Context, pcToken, mailbox string) (offer *protocol.PairOffer, pending bool, err error) {
	path := "/v1/mailboxes/" + mailbox + "/pairing"
	status, data, retryAfter, err := c.do(ctx, http.MethodGet, path, "", pcToken, nil, c.opts.RequestTimeout, true)
	if err != nil {
		return nil, false, err
	}
	switch status {
	case http.StatusOK:
		var out protocol.PairOffer
		if json.Unmarshal(data, &out) != nil {
			return nil, false, fmt.Errorf("%w: emparejamiento", ErrBadPayload)
		}
		return &out, false, nil
	case http.StatusNotFound:
		return nil, true, nil
	default:
		return nil, false, apiError(status, data, retryAfter)
	}
}

// RevealPairing publishes the PC's reveal after it accepted the phone's offer.
func (c *Client) RevealPairing(ctx context.Context, pcToken, mailbox string, reveal protocol.PairReveal) error {
	body, err := json.Marshal(reveal)
	if err != nil {
		return err
	}
	path := "/v1/mailboxes/" + mailbox + "/pairing/reveal"
	status, data, retryAfter, err := c.do(ctx, http.MethodPut, path, "", pcToken, body, c.opts.RequestTimeout, false)
	if err != nil {
		return err
	}
	if status != http.StatusNoContent {
		return apiError(status, data, retryAfter)
	}
	return nil
}

// ConfirmPairing confirms the pairing by sending the hash of the phone token.
func (c *Client) ConfirmPairing(ctx context.Context, pcToken, mailbox, phoneTokenHash string) error {
	body, err := json.Marshal(struct {
		PhoneTokenHash string `json:"phoneTokenHash"`
	}{phoneTokenHash})
	if err != nil {
		return err
	}
	path := "/v1/mailboxes/" + mailbox + "/pairing/confirm"
	status, data, retryAfter, err := c.do(ctx, http.MethodPost, path, "", pcToken, body, c.opts.RequestTimeout, false)
	if err != nil {
		return err
	}
	if status != http.StatusNoContent {
		return apiError(status, data, retryAfter)
	}
	return nil
}

// DeleteMailbox deletes the mailbox and everything in it.
func (c *Client) DeleteMailbox(ctx context.Context, token, mailbox string) error {
	path := "/v1/mailboxes/" + mailbox
	status, data, retryAfter, err := c.do(ctx, http.MethodDelete, path, "", token, nil, c.opts.DeleteTimeout, false)
	if err != nil {
		return err
	}
	if status != http.StatusNoContent {
		return apiError(status, data, retryAfter)
	}
	return nil
}

// CreateRequest posts a sealed request envelope. It is not retried because it
// is not safe to repeat blindly.
func (c *Client) CreateRequest(ctx context.Context, pcToken, mailbox string, env protocol.Envelope) (bool, error) {
	body, err := json.Marshal(env)
	if err != nil {
		return false, err
	}
	path := "/v1/mailboxes/" + mailbox + "/requests"
	status, data, retryAfter, err := c.do(ctx, http.MethodPost, path, "", pcToken, body, c.opts.RequestTimeout, false)
	if err != nil {
		return false, err
	}
	if status != http.StatusCreated {
		return false, apiError(status, data, retryAfter)
	}
	var out struct {
		Pushed bool `json:"pushed"`
	}
	if len(data) > 0 && json.Unmarshal(data, &out) != nil {
		return false, fmt.Errorf("%w: creación de solicitud", ErrBadPayload)
	}
	return out.Pushed, nil
}

// GetResponse long-polls for a response with wait=25. It performs a single
// HTTP exchange; the CLI retries transient failures with increasing backoff
// until the request expires.
func (c *Client) GetResponse(ctx context.Context, pcToken, mailbox, id string) (*protocol.Response, bool, error) {
	path := "/v1/mailboxes/" + mailbox + "/requests/" + id + "/response"
	query := "wait=" + strconv.Itoa(c.opts.LongPollWait)
	status, data, retryAfter, err := c.do(ctx, http.MethodGet, path, query, pcToken, nil, c.longTimeout, false)
	if err != nil {
		return nil, false, err
	}
	switch status {
	case http.StatusOK:
		var out protocol.Response
		if json.Unmarshal(data, &out) != nil {
			return nil, false, fmt.Errorf("%w: respuesta", ErrBadPayload)
		}
		return &out, false, nil
	case http.StatusNoContent:
		return nil, true, nil
	default:
		return nil, false, apiError(status, data, retryAfter)
	}
}

// DeleteRequest confirms reception of a response or cancels a pending request.
func (c *Client) DeleteRequest(ctx context.Context, pcToken, mailbox, id string) error {
	path := "/v1/mailboxes/" + mailbox + "/requests/" + id
	status, data, retryAfter, err := c.do(ctx, http.MethodDelete, path, "", pcToken, nil, c.opts.DeleteTimeout, false)
	if err != nil {
		return err
	}
	if status != http.StatusNoContent {
		return apiError(status, data, retryAfter)
	}
	return nil
}

// Sync leaves at most one batch of vault changes for the phone, confirms the
// ones received up to ack and returns the ones still waiting for this PC.
func (c *Client) Sync(ctx context.Context, pcToken, mailbox string, ack int64, message *protocol.SyncMessage) ([]protocol.SyncMessage, error) {
	body, err := json.Marshal(struct {
		Ack     int64                 `json:"ack"`
		Message *protocol.SyncMessage `json:"message"`
	}{ack, message})
	if err != nil {
		return nil, err
	}
	status, data, retryAfter, err := c.do(ctx, http.MethodPost, "/v1/mailboxes/"+mailbox+"/sync", "", pcToken, body, c.opts.RequestTimeout, false)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, apiError(status, data, retryAfter)
	}
	var out struct {
		Messages []protocol.SyncMessage `json:"messages"`
	}
	if json.Unmarshal(data, &out) != nil {
		return nil, fmt.Errorf("%w: sincronización", ErrBadPayload)
	}
	return out.Messages, nil
}
