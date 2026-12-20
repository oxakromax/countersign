// Package desktop muestra avisos en el escritorio mientras una solicitud espera
// respuesta en el celular. Todo es de mejor esfuerzo: si no hay sesión gráfica
// o servicio de avisos, no pasa nada.
package desktop

import (
	"context"
	"strings"
	"time"

	"github.com/godbus/dbus/v5"
)

const (
	busName    = "org.freedesktop.Notifications"
	objectPath = "/org/freedesktop/Notifications"
	appName    = "Countersign"
	callLimit  = 2 * time.Second
)

// Notice es el contenido de un aviso. Nunca debe llevar secretos.
type Notice struct {
	Summary string
	Body    string
}

// Notify muestra un aviso urgente que no se oculta solo y devuelve una función
// que lo cierra. Si el aviso no se pudo mostrar, la función no hace nada.
func Notify(n Notice) (closeFn func()) {
	noop := func() {}
	conn, err := dbus.ConnectSessionBus()
	if err != nil {
		return noop
	}
	obj := conn.Object(busName, objectPath)
	hints := map[string]dbus.Variant{
		"urgency":       dbus.MakeVariant(byte(2)), // crítico: queda en pantalla
		"category":      dbus.MakeVariant("x-countersign.request"),
		"desktop-entry": dbus.MakeVariant("countersign"),
		"sound-name":    dbus.MakeVariant("message-new-instant"),
	}
	ctx, cancel := context.WithTimeout(context.Background(), callLimit)
	defer cancel()
	var id uint32
	call := obj.CallWithContext(ctx, busName+".Notify", 0,
		appName, uint32(0), "dialog-password", n.Summary, escapeMarkup(n.Body),
		[]string{}, hints, int32(0))
	if call.Err != nil || call.Store(&id) != nil || id == 0 {
		_ = conn.Close()
		return noop
	}
	done := false
	return func() {
		if done {
			return
		}
		done = true
		cctx, ccancel := context.WithTimeout(context.Background(), callLimit)
		defer ccancel()
		_ = obj.CallWithContext(cctx, busName+".CloseNotification", 0, id).Err
		_ = conn.Close()
	}
}

// escapeMarkup evita que el texto se interprete como marcado: algunos
// escritorios aceptan un subconjunto de HTML en el cuerpo.
func escapeMarkup(s string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(s)
}
