//go:build unix

package cli

import (
	"context"
	"errors"
	"os"
	"syscall"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/config"
)

func TestPairingCtrlCDuringCodePromptDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("CSIGN_ENROLL_TOKEN", testEnrollToken)
	lineStarted := make(chan struct{}, 1)
	term.lineFn = func(ctx context.Context, _ string) (string, error) {
		select {
		case lineStarted <- struct{}{}:
		default:
		}
		<-ctx.Done()
		return "", ctx.Err()
	}
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	sp, pairToken, _ := newPhonePairing(t, p, "POCO falso")
	phoneOffer(t, fake, sp, pairToken, p.M)
	phoneFinish(t, fake, sp, pairToken, p.M)
	select {
	case <-lineStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("no llegó a pedir el código")
	}
	if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 3*time.Second)
	if res.code != 128+int(syscall.SIGINT) {
		t.Fatalf("código %d, quiero %d (err=%q)", res.code, 128+int(syscall.SIGINT), res.err)
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras Ctrl+C en el código")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("config tras Ctrl+C: %v", err)
	}
}

func TestPairingInterruptedDeletesMailbox(t *testing.T) {
	fake, deps, term, qrCh := pairingSetup(t)
	t.Setenv("CSIGN_ENROLL_TOKEN", testEnrollToken)
	done, _, _ := startCLI(t, []string{"emparejar", "--url", fake.URL()}, term, deps)
	uri := awaitQR(t, qrCh)
	p := parsePairingURI(t, uri)
	if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	res := awaitResult(t, done, 5*time.Second)
	if res.code != 128+int(syscall.SIGTERM) {
		t.Fatalf("código %d, quiero %d", res.code, 128+int(syscall.SIGTERM))
	}
	if !fake.WaitForMailboxDeleted(p.M, 2*time.Second) {
		t.Fatal("el buzón no se borró tras interrupción")
	}
	if _, err := config.LoadConfig(); !errors.Is(err, config.ErrNotPaired) {
		t.Fatalf("config tras interrupción: %v", err)
	}
}
