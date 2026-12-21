// Package cli implements the csign command line interface.
package cli

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/oxakromax/countersign/cli/internal/agent"
	"github.com/oxakromax/countersign/cli/internal/config"
	"github.com/oxakromax/countersign/cli/internal/desktop"
	"github.com/oxakromax/countersign/cli/internal/pairing"
	"github.com/oxakromax/countersign/cli/internal/worker"
	"golang.org/x/term"
)

// Version is set when building a release (see scripts/publicar-csign.sh).
var Version = "desarrollo"

// Exit codes documented in README.md.
const (
	ExitOK           = 0
	ExitUsage        = 2
	ExitDenied       = 120
	ExitExpired      = 121
	ExitUnpaired     = 122
	ExitVerification = 123
	ExitNetwork      = 124
)

// Terminal abstracts interactive terminal operations for testability.
type Terminal interface {
	Interactive() bool
	ReadLine(ctx context.Context, prompt string) (string, error)
}

// Streams groups the CLI's input/output streams.
type Streams struct {
	In       io.Reader
	Out      io.Writer
	Err      io.Writer
	Terminal Terminal
}

// Deps contains injectable dependencies. Tests adjust timings and hooks.
type Deps struct {
	Now          func() time.Time
	Hostname     func() (string, error)
	ProcRoot     string
	PollInterval time.Duration
	PendingDelay time.Duration
	RetryBase    time.Duration
	OnQR         func(uri string)
	// Notify muestra un aviso de escritorio y devuelve cómo cerrarlo. Nil en
	// pruebas; Main usa el de D-Bus.
	Notify func(desktop.Notice) func()
	// NoticeDelay retrasa el aviso de escritorio cuando todo lo pedido son
	// credenciales guardadas, que el celular puede entregar solo. 0 = sin espera.
	NoticeDelay time.Duration
	// Agent habla con el proceso local `csign agente`. Nil significa sin agente.
	Agent AgentClient
	// DefaultURL es el Worker de 'emparejar' sin --url. Vacío = obligatorio.
	DefaultURL string
	// PairingChanged avisa al agente local que cambió el emparejamiento.
	PairingChanged func()
	// SyncHint tells the agent that the phone left vault changes for this PC.
	SyncHint func()
	// Local muestra la ventana de aprobación del escritorio. Nil significa sin ventana.
	Local LocalApprover
}

// DefaultDeps returns production defaults.
func DefaultDeps() *Deps {
	return &Deps{
		Now:          time.Now,
		Hostname:     os.Hostname,
		ProcRoot:     "/proc",
		PollInterval: 2 * time.Second,
		PendingDelay: 50 * time.Millisecond,
		RetryBase:    200 * time.Millisecond,
	}
}

type app struct {
	streams Streams
	deps    *Deps
}

func (a *app) fillDefaults() {
	if a.deps == nil {
		a.deps = DefaultDeps()
	}
	if a.deps.Now == nil {
		a.deps.Now = time.Now
	}
	if a.deps.Hostname == nil {
		a.deps.Hostname = os.Hostname
	}
	if a.deps.ProcRoot == "" {
		a.deps.ProcRoot = "/proc"
	}
	if a.deps.PollInterval <= 0 {
		a.deps.PollInterval = 2 * time.Second
	}
	if a.deps.PendingDelay <= 0 {
		a.deps.PendingDelay = 50 * time.Millisecond
	}
	if a.deps.RetryBase <= 0 {
		a.deps.RetryBase = 200 * time.Millisecond
	}
	if a.streams.Out == nil {
		a.streams.Out = io.Discard
	}
	if a.streams.Err == nil {
		a.streams.Err = io.Discard
	}
	if a.streams.In == nil {
		a.streams.In = strings.NewReader("")
	}
	if a.streams.Terminal == nil {
		a.streams.Terminal = nonInteractiveTerminal{}
	}
}

func (a *app) fail(code int, format string, args ...any) int {
	fmt.Fprintf(a.streams.Err, "Error: "+format+"\n", args...)
	return code
}

func (a *app) sleep(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
			return nil
		}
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

func mapConfigErr(err error) int {
	switch {
	case errors.Is(err, config.ErrInvalidIdentity):
		return ExitVerification
	case errors.Is(err, config.ErrKeyringUnavailable), errors.Is(err, config.ErrNotPaired):
		return ExitUnpaired
	default:
		return ExitUnpaired
	}
}

// Main runs the CLI with the real process streams and exits semantics.
func Main(args []string) int {
	return Run(args, Streams{
		In:       os.Stdin,
		Out:      os.Stdout,
		Err:      os.Stderr,
		Terminal: newRealTerminal(os.Stdin, os.Stdout),
	}, productionDeps())
}

func productionDeps() *Deps {
	d := DefaultDeps()
	d.Notify = desktop.Notify
	d.NoticeDelay = 8 * time.Second
	d.Agent = agentBridge{}
	d.Local = agentBridge{}
	d.DefaultURL = pairing.WorkerURL()
	d.PairingChanged = agentBridge{}.pairingChanged
	d.SyncHint = agentBridge{}.syncHint
	return d
}

// Run executes the CLI with injected streams and dependencies, returning the
// process exit code.
func Run(args []string, streams Streams, deps *Deps) int {
	a := &app{streams: streams, deps: deps}
	a.fillDefaults()
	if len(args) == 0 {
		a.printMainHelp(a.streams.Err)
		return ExitUsage
	}
	switch args[0] {
	case "agente", "olvidar", "boveda", "bóveda", "credenciales":
		if runtime.GOOS != "linux" {
			return a.fail(ExitUsage, "'csign %s' solo funciona en Linux. En este sistema responde desde el celular.", args[0])
		}
	}
	switch args[0] {
	case "--help", "-h", "help", "ayuda":
		a.printMainHelp(a.streams.Out)
		return ExitOK
	case "--version", "version", "versión":
		fmt.Fprintln(a.streams.Out, "csign "+Version)
		return ExitOK
	case "emparejar":
		return a.runPair(args[1:])
	case "pedir":
		return a.runPedir(args[1:])
	case "aprobar":
		return a.runAprobar(args[1:])
	case "preguntar":
		return a.runPreguntar(args[1:])
	case "estado":
		return a.runStatus(args[1:])
	case "desemparejar":
		return a.runUnpair(args[1:])
	case "agente":
		return agent.RunAgente(context.Background(), args[1:], a.streams.In, a.streams.Out, a.streams.Err)
	case "olvidar":
		return agent.RunOlvidar(context.Background(), args[1:], a.streams.In, a.streams.Out, a.streams.Err)
	case "credenciales":
		return agent.RunCredenciales(context.Background(), args[1:], a.streams.In, a.streams.Out, a.streams.Err)
	case "boveda", "bóveda":
		return agent.RunBoveda(context.Background(), args[1:], a.streams.In, a.streams.Out, a.streams.Err)
	default:
		return a.fail(ExitUsage, "comando desconocido. Usa 'csign --help'.")
	}
}

func (a *app) printMainHelp(w io.Writer) {
	fmt.Fprint(w, `Uso: csign <comando> [opciones]

Comandos:
  emparejar [--url URL]
      Crea el buzón, muestra el QR y espera la oferta del celular. Publica la
      revelación y pide escribir el código de 6 dígitos que muestra el celular
      (nunca muestra el del PC); tras 3 intentos fallidos borra el buzón.
      No hace falta cuenta. --url solo se usa con un Worker propio.

  pedir --motivo TEXTO [--env NOMBRE[=@credencial]]... [--texto NOMBRE[=@credencial]]...
        [--stdin[=@credencial]] [--etiqueta NOMBRE=descripción]... [--vence 5m] -- comando args...
      Pide uno o más campos (1 a 8) y, solo si se aprueba, ejecuta el comando.
      --env pide un secreto y lo entrega por variable de entorno; --texto pide
      un texto visible y lo entrega por variable de entorno; --stdin (máximo
      uno, campo STDIN) entrega su secreto por la entrada estándar.

  aprobar --motivo TEXTO [--vence 5m] [--comprobante] [-- comando args...]
      Pide una aprobación sin campos. Si hay comando, lo ejecuta al aprobar;
      sin comando, sale con 0 si se aprueba y 120 si se rechaza. Con
      --comprobante no ejecuta nada: imprime la aprobación firmada por el
      celular para que otro programa la verifique.

  preguntar --motivo TEXTO --texto NOMBRE[=@credencial]... [--etiqueta NOMBRE=descripción]...
            [--vence 5m]
      Sin comando: pide solo campos de texto y, si se aprueba, imprime por
      stdout un objeto JSON {"NOMBRE":"valor"}. No acepta campos secretos.

  estado
      Muestra el estado del emparejamiento.

  desemparejar [--solo-local]
      Borra el buzón en el Worker y el emparejamiento local. Con --solo-local
      borra solo lo local aunque el Worker no responda.

  agente iniciar|desbloquear|bloquear|estado
      Proceso local que recuerda valores aprobados con "Recordar en este PC" y
      guarda la bóveda del escritorio. Con la bóveda desbloqueada, las
      solicitudes de este PC también se pueden responder en una ventana.

  olvidar [--buzon BUZON]
      Borra los valores recordados por 'csign agente'.

  boveda crear|agregar NOMBRE [--texto] [--stdin]|quitar NOMBRE...|listar|sincronizar
      Administra la bóveda del escritorio, cifrada con un PIN. Lo que agregas o
      quitas también cambia en el celular, si activaste la sincronización ahí.
      Con --stdin, 'agregar' lee el valor de una tubería (para scripts y agentes).

  credenciales [--json]
      Lista los nombres y tipos de las credenciales de este PC y del celular
      (nunca los valores), y cuáles responde el celular solo, sin huella, y
      hasta cuándo. Mírala antes de pedirle a la persona un valor.

  version
      Muestra la versión instalada.

'agente', 'olvidar', 'boveda' y 'credenciales' solo funcionan en Linux.

Códigos de salida:
  0    éxito (si se ejecuta un comando, se devuelve su código tal cual)
  2    uso incorrecto (incluye textos que no son UTF-8 válido)
  120  solicitud rechazada, emparejamiento rechazado o código incorrecto 3 veces
  121  solicitud vencida
  122  sin emparejar (o llavero no disponible)
  123  fallo de verificación, ejecutable cambiado o ilegible, o secreto con NUL
  124  fallo de red o del servidor
  Si el comando muere por una señal, se devuelve 128+N.
`)
}

type nonInteractiveTerminal struct{}

func (nonInteractiveTerminal) Interactive() bool { return false }
func (nonInteractiveTerminal) ReadLine(context.Context, string) (string, error) {
	return "", errors.New("no hay terminal interactiva")
}

type realTerminal struct {
	in     *os.File
	out    *os.File
	reader *bufio.Reader
}

func newRealTerminal(in, out *os.File) *realTerminal {
	return &realTerminal{in: in, out: out, reader: bufio.NewReader(in)}
}

func (t *realTerminal) Interactive() bool {
	return term.IsTerminal(int(t.in.Fd())) && term.IsTerminal(int(t.out.Fd()))
}

func (t *realTerminal) ReadLine(ctx context.Context, prompt string) (string, error) {
	fmt.Fprint(t.out, prompt)
	type lineResult struct {
		line string
		err  error
	}
	ch := make(chan lineResult, 1)
	go func() {
		line, err := t.reader.ReadString('\n')
		ch <- lineResult{line: line, err: err}
	}()
	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case r := <-ch:
		if r.err != nil {
			if errors.Is(r.err, io.EOF) && r.line != "" {
				return strings.TrimRight(r.line, "\r\n"), nil
			}
			return "", r.err
		}
		return strings.TrimRight(r.line, "\r\n"), nil
	}
}

func workerClient(cfgURL string, deps *Deps) (*worker.Client, error) {
	return worker.NewClient(cfgURL, worker.Options{RetryBase: deps.RetryBase})
}
