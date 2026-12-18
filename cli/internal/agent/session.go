package agent

import (
	"context"

	"github.com/godbus/dbus/v5"
)

// dbusSessionWatcher listens on the session bus for screen saver activation
// and logind session lock signals.
type dbusSessionWatcher struct{}

func (dbusSessionWatcher) Watch(ctx context.Context, onLock func()) error {
	conn, err := dbus.ConnectSessionBus(dbus.WithContext(ctx))
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.AddMatchSignalContext(ctx,
		dbus.WithMatchInterface("org.freedesktop.ScreenSaver"),
		dbus.WithMatchMember("ActiveChanged"),
	); err != nil {
		return err
	}
	if err := conn.AddMatchSignalContext(ctx,
		dbus.WithMatchInterface("org.freedesktop.login1.Session"),
		dbus.WithMatchMember("Lock"),
	); err != nil {
		return err
	}
	ch := make(chan *dbus.Signal, 16)
	conn.Signal(ch)
	defer conn.RemoveSignal(ch)
	for {
		select {
		case <-ctx.Done():
			return nil
		case sig, ok := <-ch:
			if !ok {
				return nil
			}
			if sig == nil {
				continue
			}
			switch sig.Name {
			case "org.freedesktop.ScreenSaver.ActiveChanged":
				if len(sig.Body) > 0 {
					if active, ok := sig.Body[0].(bool); ok && active {
						onLock()
					}
				}
			case "org.freedesktop.login1.Session.Lock":
				onLock()
			}
		}
	}
}
