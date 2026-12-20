//go:build unix

package cli

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func TestCleanupRegisteredBeforePOST(t *testing.T) {
	t.Run("conexion_cortada", func(t *testing.T) {
		fx := newFixture(t)
		witness := filepath.Join(t.TempDir(), "witness")
		var mu sync.Mutex
		var postID, deletePath string
		fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
			if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/requests") {
				raw, _ := io.ReadAll(r.Body)
				var env protocol.Envelope
				_ = json.Unmarshal(raw, &env)
				mu.Lock()
				postID = env.ID
				mu.Unlock()
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte(`{"error":"busy"}`))
				return true
			}
			if r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/requests/") {
				mu.Lock()
				deletePath = r.URL.Path
				mu.Unlock()
				w.WriteHeader(http.StatusNoContent)
				return true
			}
			return false
		})
		args := []string{"pedir", "--motivo", "limpieza", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
		out := awaitResult(t, done, 5*time.Second)
		if out.code != ExitNetwork {
			t.Fatalf("código %d, quiero %d", out.code, ExitNetwork)
		}
		mu.Lock()
		id, del := postID, deletePath
		mu.Unlock()
		if id == "" || !strings.HasSuffix(del, "/requests/"+id) {
			t.Fatalf("no borró la solicitud tras fallar el POST: id=%q delete=%q", id, del)
		}
	})

	t.Run("ctrl_c", func(t *testing.T) {
		fx := newFixture(t)
		witness := filepath.Join(t.TempDir(), "witness")
		started := make(chan struct{}, 1)
		release := make(chan struct{})
		t.Cleanup(func() { close(release) })
		var mu sync.Mutex
		deleted := false
		fx.fake.SetHook(func(w http.ResponseWriter, r *http.Request) bool {
			if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/requests") {
				select {
				case started <- struct{}{}:
				default:
				}
				select {
				case <-r.Context().Done():
				case <-release:
				}
				return true
			}
			if r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/requests/") {
				mu.Lock()
				deleted = true
				mu.Unlock()
				w.WriteHeader(http.StatusNoContent)
				return true
			}
			return false
		})
		args := []string{"pedir", "--motivo", "limpieza senal", "--env", "TOKEN", "--", "sh", "-c", `touch "$1"`, "sh", witness}
		done, _, _ := startCLI(t, args, &mockTerminal{}, defaultTestDeps())
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatal("no llegó el POST")
		}
		if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
			t.Fatal(err)
		}
		out := awaitResult(t, done, 3*time.Second)
		if out.code != 128+int(syscall.SIGINT) {
			t.Fatalf("código %d, quiero %d", out.code, 128+int(syscall.SIGINT))
		}
		mu.Lock()
		wasDeleted := deleted
		mu.Unlock()
		if !wasDeleted {
			t.Fatal("no intentó borrar la solicitud tras Ctrl+C")
		}
		if _, err := os.Stat(witness); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("el comando se ejecutó")
		}
	})
}
