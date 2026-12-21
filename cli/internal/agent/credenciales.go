package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sort"
	"time"
)

const credencialesUso = `Uso: csign credenciales [--json]

Muestra qué credenciales existen, sin sus valores: las de la bóveda de este PC y
las que el celular dijo tener, y cuáles responde el celular solo, sin pedir la
huella, y hasta cuándo. Antes de pedirle a la persona un valor, mira aquí si
su @nombre ya existe o responde solo.

Con --json imprime [{"name","type","pc","phone","auto"}]; "auto" es 0 si el
celular no responde solo ahora, -1 si no vence, o el vencimiento en milisegundos
Unix.

Necesita 'csign agente' en ejecución, con la bóveda desbloqueada y la
sincronización con el celular activa.`

// credentialInfo is one line of `csign credenciales`: a name from the desktop
// vault, from the phone's list, or both. Never a value.
type credentialInfo struct {
	Name  string `json:"name"`
	Type  string `json:"type"`
	PC    bool   `json:"pc"`
	Phone bool   `json:"phone"`
	// Auto is 0 if the phone would not answer by itself now, -1 if it would
	// with no expiry, or until when in Unix milliseconds.
	Auto int64 `json:"auto"`

	pcType, phoneType string
}

// mergeCredentials joins the desktop vault and the phone's list by name, sorted.
// A rule that has already expired by now counts as none.
func mergeCredentials(pc []VaultEntry, phone PhoneCatalog, now time.Time) []credentialInfo {
	byName := map[string]*credentialInfo{}
	get := func(name string) *credentialInfo {
		if c, ok := byName[name]; ok {
			return c
		}
		c := &credentialInfo{Name: name}
		byName[name] = c
		return c
	}
	for _, e := range pc {
		c := get(e.Name)
		c.PC, c.pcType, c.Type = true, e.Type, e.Type
	}
	for _, e := range phone.Entries {
		c := get(e.Name)
		c.Phone, c.phoneType = true, e.Type
		if c.Type == "" {
			c.Type = e.Type
		}
		switch {
		case e.Auto == -1:
			c.Auto = -1
		case e.Auto > now.UnixMilli():
			c.Auto = e.Auto
		}
	}
	out := make([]credentialInfo, 0, len(byName))
	for _, c := range byName {
		out = append(out, *c)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func typeLabel(t string) string {
	if t == typeText {
		return "texto"
	}
	return "secreto"
}

// describeCredential is the text after the name.
func describeCredential(c credentialInfo, loc *time.Location) string {
	tipo := typeLabel(c.Type)
	if c.PC && c.Phone && c.pcType != c.phoneType {
		tipo = typeLabel(c.pcType) + " en el PC, " + typeLabel(c.phoneType) + " en el celular"
	}
	where := ""
	switch {
	case c.PC && c.Phone:
		where = "en este PC y en el celular"
	case c.Phone:
		where = "en el celular"
	default:
		where = "en este PC"
	}
	out := tipo + ", " + where
	switch {
	case c.Auto == -1:
		out += ", automática, sin vencimiento"
	case c.Auto > 0:
		out += ", automática hasta " + time.UnixMilli(c.Auto).In(loc).Format("2006-01-02 15:04")
	}
	return out
}

// RunCredenciales implements `csign credenciales`.
func RunCredenciales(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	_, stdout, stderr = normalizeIO(stdin, stdout, stderr)
	asJSON := false
	for _, arg := range args {
		switch arg {
		case "-h", "--help", "help", "ayuda":
			fmt.Fprintln(stdout, credencialesUso)
			return exitOK
		case "--json":
			asJSON = true
		default:
			fmt.Fprintln(stderr, "Error: "+credencialesUso[:len("Uso: csign credenciales [--json]")])
			return exitUsage
		}
	}
	c, err := Dial(ctx)
	if err != nil {
		return commandError(stderr, err)
	}
	entries, err := c.ListVault(ctx)
	if errors.Is(err, ErrUnavailable) {
		fmt.Fprintln(stderr, "La bóveda del escritorio está cerrada: ábrela con 'csign agente desbloquear'.")
		return exitError
	}
	if err != nil {
		return commandError(stderr, err)
	}
	phone, err := c.Catalog(ctx)
	if err != nil {
		return commandError(stderr, err)
	}
	switch {
	case !phone.Active:
		if st, err := c.Status(ctx); err == nil && !st.Paired {
			fmt.Fprintln(stderr, "Este PC no está emparejado con un celular ('csign emparejar'). Con 'csign boveda listar' ves solo lo de este PC.")
		} else {
			fmt.Fprintln(stderr, "La sincronización con el celular aún no está activa: abre la app del celular y acéptala. Con 'csign boveda listar' ves solo lo de este PC.")
		}
		return exitError
	case !phone.Received:
		fmt.Fprintln(stderr, "El celular aún no envía su lista de credenciales: abre la app del celular (si no la actualizaste, hazlo). Con 'csign boveda listar' ves solo lo de este PC.")
		return exitError
	}
	list := mergeCredentials(entries, phone, time.Now())
	if asJSON {
		raw, err := json.Marshal(list)
		if err != nil {
			return commandError(stderr, err)
		}
		fmt.Fprintln(stdout, string(raw))
		return exitOK
	}
	if len(list) == 0 {
		fmt.Fprintln(stdout, "No hay credenciales guardadas, ni en este PC ni en el celular.")
		return exitOK
	}
	for _, e := range list {
		fmt.Fprintf(stdout, "%s (%s)\n", e.Name, describeCredential(e, time.Local))
	}
	return exitOK
}
