//go:build linux

package agent

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func installFakeZenity(t *testing.T) func(body string) {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	path := filepath.Join(dir, "zenity")
	return func(body string) {
		writeFakeScript(t, path, body)
	}
}

func TestCommandsVaultRememberAndForget(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	setFake := installFakeZenity(t)
	var out, errOut bytes.Buffer
	run := func(fn func([]string, *bytes.Buffer, *bytes.Buffer) int, args ...string) int {
		out.Reset()
		errOut.Reset()
		return fn(args, &out, &errOut)
	}
	agente := func(args ...string) int {
		return run(func(a []string, o, e *bytes.Buffer) int {
			return RunAgente(ctx, a, strings.NewReader(""), o, e)
		}, args...)
	}
	boveda := func(args ...string) int {
		return run(func(a []string, o, e *bytes.Buffer) int {
			return RunBoveda(ctx, a, strings.NewReader(""), o, e)
		}, args...)
	}
	bovedaIn := func(stdin string, args ...string) int {
		return run(func(a []string, o, e *bytes.Buffer) int {
			return RunBoveda(ctx, a, strings.NewReader(stdin), o, e)
		}, args...)
	}
	olvidar := func(args ...string) int {
		return run(func(a []string, o, e *bytes.Buffer) int {
			return RunOlvidar(ctx, a, strings.NewReader(""), o, e)
		}, args...)
	}

	if code := agente("estado"); code != 0 || !strings.Contains(out.String(), "Bóveda: cerrada") {
		t.Fatalf("estado inicial inesperado: code=%d", code)
	}

	setFake("printf '%s\\n' '654321'\n")
	if code := boveda("crear"); code != 0 || !strings.Contains(out.String(), "Bóveda creada") {
		t.Fatalf("crear bóveda falló: code=%d err=%s", code, errOut.String())
	}
	if strings.Contains(out.String()+errOut.String(), "654321") {
		t.Fatalf("el PIN apareció en la salida")
	}

	setFake("printf '%s\\n' 'valor-secreto-cmd'\n")
	if code := boveda("agregar", "token-npm"); code != 1 || !strings.Contains(errOut.String(), "cerrada") {
		t.Fatalf("agregar con bóveda cerrada debió fallar: code=%d", code)
	}
	if strings.Contains(out.String()+errOut.String(), "valor-secreto-cmd") {
		t.Fatalf("un valor apareció en la salida")
	}

	setFake("printf '%s\\n' '654321'\n")
	if code := agente("desbloquear"); code != 0 || !strings.Contains(out.String(), "desbloqueada") {
		t.Fatalf("desbloquear falló: code=%d err=%s", code, errOut.String())
	}
	if strings.Contains(out.String()+errOut.String(), "654321") {
		t.Fatalf("el PIN apareció en la salida")
	}
	if code := agente("estado"); code != 0 || !strings.Contains(out.String(), "Bóveda: abierta") {
		t.Fatalf("estado abierto inesperado: code=%d", code)
	}

	setFake("printf '%s\\n' 'valor-secreto-cmd'\n")
	if code := boveda("agregar", "token-npm"); code != 0 {
		t.Fatalf("agregar secreto falló: code=%d", code)
	}
	if strings.Contains(out.String()+errOut.String(), "valor-secreto-cmd") {
		t.Fatalf("un valor apareció en la salida")
	}
	setFake("printf '%s\\n' 'valor-texto-cmd'\n")
	if code := boveda("agregar", "usuario", "--texto"); code != 0 {
		t.Fatalf("agregar texto falló: code=%d", code)
	}
	if strings.Contains(out.String()+errOut.String(), "valor-texto-cmd") {
		t.Fatalf("un valor apareció en la salida")
	}
	setFake("exit 99\n") // --stdin must never fall back to a window
	if code := bovedaIn("valor-tuberia-cmd\n", "agregar", "token-ci", "--stdin"); code != 0 {
		t.Fatalf("agregar --stdin falló: code=%d err=%s", code, errOut.String())
	}
	if strings.Contains(out.String()+errOut.String(), "valor-tuberia-cmd") {
		t.Fatalf("un valor de --stdin apareció en la salida")
	}
	for _, bad := range []string{"", "\n", "a\x00b", strings.Repeat("x", maxStdinValue+1), "\xff\xfe"} {
		if code := bovedaIn(bad, "agregar", "token-malo", "--stdin"); code != exitUsage {
			t.Fatalf("agregar --stdin con %q debió fallar con uso: code=%d", bad, code)
		}
	}
	if code := bovedaIn(strings.Repeat("y", maxStdinValue)+"\r\n", "agregar", "token-largo", "--stdin"); code != 0 {
		t.Fatalf("agregar --stdin del largo máximo falló: code=%d err=%s", code, errOut.String())
	}
	if code := boveda("listar"); code != 0 ||
		!strings.Contains(out.String(), "token-ci (secreto)") ||
		!strings.Contains(out.String(), "token-largo (secreto)") ||
		strings.Contains(out.String(), "token-malo") ||
		!strings.Contains(out.String(), "token-npm (secreto)") ||
		!strings.Contains(out.String(), "usuario (texto)") {
		t.Fatalf("listar no mostró nombre y tipo: %s", out.String())
	}
	listado := out.String()
	if strings.Contains(listado, "valor-secreto-cmd") || strings.Contains(listado, "valor-texto-cmd") {
		t.Fatalf("listar mostró un valor")
	}

	if code := agente("bloquear"); code != 0 || !strings.Contains(out.String(), "bloqueada") {
		t.Fatalf("bloquear falló: code=%d", code)
	}
	if code := agente("estado"); code != 0 || !strings.Contains(out.String(), "Bóveda: cerrada") {
		t.Fatalf("estado tras bloquear inesperado: code=%d", code)
	}
	setFake("printf '%s\\n' '000000'\n")
	if code := agente("desbloquear"); code != 1 || !strings.Contains(errOut.String(), "PIN incorrecto") {
		t.Fatalf("PIN erróneo debió fallar: code=%d", code)
	}
	if strings.Contains(out.String()+errOut.String(), "000000") {
		t.Fatalf("el PIN erróneo apareció en la salida")
	}
	setFake("printf '%s\\n' '654321'\n")
	if code := agente("desbloquear"); code != 0 {
		t.Fatalf("desbloquear tras error falló: code=%d", code)
	}
	if code := boveda("quitar", "token-npm"); code != 0 {
		t.Fatalf("quitar falló: code=%d", code)
	}
	if code := boveda("listar"); code != 0 || strings.Contains(out.String(), "token-npm") || !strings.Contains(out.String(), "usuario (texto)") {
		t.Fatalf("listar tras quitar inesperado: %s", out.String())
	}

	client, err := Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	exp := time.Now().Add(time.Hour)
	in := []protocol.Input{{Name: "A", Type: typeSecret, Saved: "token"}}
	if err := client.Remember(ctx, "buzon1", in, []string{"secreto-recordado"}, exp); err != nil {
		t.Fatal(err)
	}
	if err := client.Remember(ctx, "buzon2", in, []string{"secreto-recordado-dos"}, exp); err != nil {
		t.Fatal(err)
	}
	if code := olvidar("--buzon", "buzon1"); code != 0 {
		t.Fatalf("olvidar --buzon falló: code=%d", code)
	}
	st, err := client.Status(ctx)
	if err != nil || st.Remembered != 1 {
		t.Fatalf("olvidar por buzón dejó cantidad inesperada")
	}
	if _, ok, _ := client.Lookup(ctx, "buzon1", in); ok {
		t.Fatalf("buzon1 debió olvidarse")
	}
	if _, ok, _ := client.Lookup(ctx, "buzon2", in); !ok {
		t.Fatalf("buzon2 no debió olvidarse")
	}
	if code := olvidar(); code != 0 {
		t.Fatalf("olvidar todo falló: code=%d", code)
	}
	st, err = client.Status(ctx)
	if err != nil || st.Remembered != 0 {
		t.Fatalf("olvidar todo dejó valores")
	}

	if code := agente("desconocido"); code != 2 {
		t.Fatalf("subcomando desconocido debió devolver 2")
	}
	if code := boveda(); code != 2 {
		t.Fatalf("boveda sin argumentos debió devolver 2")
	}
	if code := olvidar("--buzon"); code != 2 {
		t.Fatalf("olvidar sin valor debió devolver 2")
	}
}

func TestBovedaCreatePINMismatch(t *testing.T) {
	_, opts, _ := testEnv(t)
	ctx, cancel, done := startServer(t, opts)
	defer func() {
		cancel()
		<-done
	}()
	setFake := installFakeZenity(t)
	setFake(`case " $* " in
  *"repite el PIN"*) printf '%s\n' '111111' ;;
  *) printf '%s\n' '654321' ;;
esac
`)
	var out, errOut bytes.Buffer
	code := RunBoveda(ctx, []string{"crear"}, strings.NewReader(""), &out, &errOut)
	if code != 1 || !strings.Contains(errOut.String(), "no coinciden") {
		t.Fatalf("PIN distinto debió fallar: code=%d", code)
	}
	if strings.Contains(out.String()+errOut.String(), "111111") || strings.Contains(out.String()+errOut.String(), "654321") {
		t.Fatalf("un PIN apareció en la salida")
	}
	if _, err := os.Stat(filepath.Join(opts.DataDir, "boveda")); err == nil {
		t.Fatalf("no debió crearse bóveda con PIN distinto")
	}
}
