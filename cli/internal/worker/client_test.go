package worker

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func TestNormalizeURL(t *testing.T) {
	valid := []struct{ in, want string }{
		{"https://worker.example/", "https://worker.example"},
		{"https://worker.example/api/", "https://worker.example/api"},
		{"http://localhost:8787", "http://localhost:8787"},
		{"http://127.0.0.1:8787/", "http://127.0.0.1:8787"},
		{"http://[::1]:8787", "http://[::1]:8787"},
	}
	for _, tc := range valid {
		got, err := NormalizeURL(tc.in)
		if err != nil || got != tc.want {
			t.Errorf("%q: got %q err %v", tc.in, got, err)
		}
	}
	invalid := []string{
		"",
		"http://worker.example",
		"http://127.0.0.1.evil.example",
		"ftp://localhost",
		"https://user:pass@worker.example",
		"https://worker.example/?x=1",
		"https://worker.example/#frag",
		"worker.example",
	}
	for _, in := range invalid {
		if _, err := NormalizeURL(in); err == nil {
			t.Errorf("%q fue aceptada", in)
		}
	}
}

func TestNoRedirectFollowed(t *testing.T) {
	var targetHits atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		targetHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer target.Close()
	var sourceHits atomic.Int32
	source := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sourceHits.Add(1)
		http.Redirect(w, r, target.URL+"/robado", http.StatusFound)
	}))
	defer source.Close()
	c, err := NewClient(source.URL, Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	_, _, err = c.GetPairing(context.Background(), "token", "mailbox")
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Status != http.StatusFound {
		t.Fatalf("error %v", err)
	}
	if targetHits.Load() != 0 {
		t.Fatal("siguió la redirección")
	}
	if sourceHits.Load() != 1 {
		t.Fatalf("reintentó una redirección: %d", sourceHits.Load())
	}
}

func noSleep(context.Context, time.Duration) error { return nil }

func TestRetriesOnlySafeAndIncreasing(t *testing.T) {
	var mu sync.Mutex
	var sleeps []time.Duration
	sleep := func(_ context.Context, d time.Duration) error {
		mu.Lock()
		sleeps = append(sleeps, d)
		mu.Unlock()
		return nil
	}
	var getHits, postHits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			n := getHits.Add(1)
			if n <= 2 {
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte(`{"error":"busy"}`))
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"spki":"c3BraQ","ephPub":"ZXBo","name":"POCO","mac":"bWFj"}`))
			return
		}
		postHits.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = w.Write([]byte(`{"error":"busy"}`))
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RetryAttempts: 4, RetryBase: 5 * time.Millisecond, Sleep: sleep})
	if err != nil {
		t.Fatal(err)
	}
	p, pending, err := c.GetPairing(context.Background(), "tok", "mb")
	if err != nil || pending || p == nil || p.Name != "POCO" {
		t.Fatalf("GetPairing: %+v pending=%v err=%v", p, pending, err)
	}
	if getHits.Load() != 3 {
		t.Fatalf("GET hits %d, quiero 3", getHits.Load())
	}
	mu.Lock()
	gotSleeps := append([]time.Duration(nil), sleeps...)
	mu.Unlock()
	if len(gotSleeps) != 2 || gotSleeps[0] != 5*time.Millisecond || gotSleeps[1] != 10*time.Millisecond {
		t.Fatalf("esperas %v, quiero [5ms 10ms]", gotSleeps)
	}
	// POST must not be retried.
	_, err = c.CreateMailbox(context.Background(), "enroll", "mb", "h1", "h2")
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Status != http.StatusServiceUnavailable {
		t.Fatalf("CreateMailbox error %v", err)
	}
	if postHits.Load() != 1 {
		t.Fatalf("POST reintentado: %d", postHits.Load())
	}
	mu.Lock()
	if len(sleeps) != 2 {
		t.Fatalf("POST generó esperas: %v", sleeps)
	}
	mu.Unlock()
}

func TestResponseSizeLimit(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(strings.Repeat("a", maxResponseBody+1)))
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	_, _, err = c.GetPairing(context.Background(), "tok", "mb")
	if !errors.Is(err, ErrNetwork) {
		t.Fatalf("respuesta gigante: %v", err)
	}
}

func TestRequestTimeout(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-time.After(500 * time.Millisecond):
		case <-r.Context().Done():
		}
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RequestTimeout: 50 * time.Millisecond, RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	_, _, err = c.GetPairing(context.Background(), "tok", "mb")
	if err == nil {
		t.Fatal("timeout no detectado")
	}
	if time.Since(start) > 400*time.Millisecond {
		t.Fatalf("tardó demasiado: %v", time.Since(start))
	}
}

func TestLongPollUsesWait25(t *testing.T) {
	var gotWait string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotWait = r.URL.Query().Get("wait")
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	res, pending, err := c.GetResponse(context.Background(), "tok", "mb", "id")
	if err != nil || !pending || res != nil {
		t.Fatalf("res=%v pending=%v err=%v", res, pending, err)
	}
	if gotWait != "25" {
		t.Fatalf("wait=%q, quiero 25", gotWait)
	}
}

func TestBadPayloadAndAPIError(t *testing.T) {
	mode := "bad"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if mode == "bad" {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("no-json"))
			return
		}
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"unauthorized"}`))
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := c.GetPairing(context.Background(), "tok", "mb"); !errors.Is(err, ErrBadPayload) {
		t.Fatalf("payload inválido: %v", err)
	}
	mode = "err"
	_, _, err = c.GetPairing(context.Background(), "tok", "mb")
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Status != 401 || apiErr.Code != "unauthorized" {
		t.Fatalf("APIError: %v", err)
	}
}

func TestParseRetryAfter(t *testing.T) {
	now := time.Unix(1800000000, 0).UTC()
	if got := parseRetryAfter("7", now); got != 7*time.Second {
		t.Fatalf("segundos: %v", got)
	}
	if got := parseRetryAfter("0", now); got != 0 {
		t.Fatalf("cero: %v", got)
	}
	if got := parseRetryAfter("-3", now); got != 0 {
		t.Fatalf("negativo: %v", got)
	}
	future := now.Add(12 * time.Second).Format(http.TimeFormat)
	if got := parseRetryAfter(future, now); got != 12*time.Second {
		t.Fatalf("fecha futura: %v", got)
	}
	past := now.Add(-5 * time.Second).Format(http.TimeFormat)
	if got := parseRetryAfter(past, now); got != 0 {
		t.Fatalf("fecha pasada: %v", got)
	}
	if got := parseRetryAfter("basura", now); got != 0 {
		t.Fatalf("basura: %v", got)
	}
}

func TestGetPairing429ReturnsRetryAfterWithoutInternalRetry(t *testing.T) {
	var hits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Retry-After", "7")
		w.WriteHeader(http.StatusTooManyRequests)
		_, _ = w.Write([]byte(`{"error":"rate_limited"}`))
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	_, _, err = c.GetPairing(context.Background(), "tok", "mb")
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Status != http.StatusTooManyRequests || apiErr.RetryAfter != 7*time.Second {
		t.Fatalf("error inesperado: %v", err)
	}
	if hits.Load() != 1 {
		t.Fatalf("reintentó internamente un 429: %d", hits.Load())
	}
}

func TestHTTP2DisabledAndNoTokenWithGODEBUG(t *testing.T) {
	c, err := NewClient("https://worker.example", Options{})
	if err != nil {
		t.Fatal(err)
	}
	tr := c.http.Transport.(*http.Transport)
	if tr.ForceAttemptHTTP2 || tr.TLSNextProto == nil || len(tr.TLSNextProto) != 0 {
		t.Fatal("el transporte no desactiva HTTP/2")
	}

	var sawHTTP2 atomic.Bool
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 1 {
			sawHTTP2.Store(true)
		}
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/v1/mailboxes":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"pairingExpiresAt":1800000300}`))
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/pairing"):
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"spki":"c3BraQ","ephPub":"ZXBo","name":"POCO","mac":"bWFj"}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()
	cert := srv.Certificate()
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert.Raw})
	certFile := filepath.Join(t.TempDir(), "cert.pem")
	if err := os.WriteFile(certFile, pemBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	serverName := ""
	if len(cert.DNSNames) > 0 {
		serverName = cert.DNSNames[0]
	} else if len(cert.IPAddresses) > 0 {
		serverName = cert.IPAddresses[0].String()
	}
	const enrollToken = "enroll-token-secreto-falso"
	const pcToken = "pc-token-secreto-falso"
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestHTTP2HelperProcess$")
	var env []string
	for _, kv := range os.Environ() {
		key := kv
		if i := strings.IndexByte(kv, '='); i >= 0 {
			key = kv[:i]
		}
		if strings.HasPrefix(key, "CSIGN_TEST_") || key == "GODEBUG" {
			continue
		}
		env = append(env, kv)
	}
	cmd.Env = append(env,
		"GODEBUG=http2debug=1",
		"CSIGN_H2_HELPER=1",
		"CSIGN_TEST_URL="+srv.URL,
		"CSIGN_TEST_ENROLL="+enrollToken,
		"CSIGN_TEST_TOKEN="+pcToken,
		"CSIGN_TEST_CERT="+certFile,
		"CSIGN_TEST_SERVERNAME="+serverName,
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("helper: %v\n%s", err, out)
	}
	if sawHTTP2.Load() {
		t.Fatal("el servidor vio HTTP/2")
	}
	if strings.Contains(string(out), enrollToken) || strings.Contains(string(out), pcToken) {
		t.Fatalf("GODEBUG=http2debug=1 filtró un token: %s", out)
	}
}

func TestHTTP2HelperProcess(t *testing.T) {
	if os.Getenv("CSIGN_H2_HELPER") != "1" {
		return
	}
	certFile := os.Getenv("CSIGN_TEST_CERT")
	pemBytes, err := os.ReadFile(certFile)
	if err != nil {
		os.Exit(3)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		os.Exit(3)
	}
	c, err := NewClient(os.Getenv("CSIGN_TEST_URL"), Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		os.Exit(4)
	}
	tr := c.http.Transport.(*http.Transport)
	tr.TLSClientConfig = &tls.Config{RootCAs: pool, ServerName: os.Getenv("CSIGN_TEST_SERVERNAME")}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := c.CreateMailbox(ctx, os.Getenv("CSIGN_TEST_ENROLL"), "mb-helper", "pc-hash", "pair-hash"); err != nil {
		os.Exit(5)
	}
	if _, _, err := c.GetPairing(ctx, os.Getenv("CSIGN_TEST_TOKEN"), "mb-helper"); err != nil {
		os.Exit(6)
	}
	os.Exit(0)
}

func TestGetResponseParses(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"body":"Yg","alg":"HS256","sig":"cw"}`))
	}))
	defer server.Close()
	c, err := NewClient(server.URL, Options{RetryBase: time.Millisecond, Sleep: noSleep})
	if err != nil {
		t.Fatal(err)
	}
	res, pending, err := c.GetResponse(context.Background(), "tok", "mb", "id")
	if err != nil || pending || res == nil || res.Alg != protocol.AlgHS256 || res.Body != "Yg" {
		t.Fatalf("res=%+v pending=%v err=%v", res, pending, err)
	}
}
