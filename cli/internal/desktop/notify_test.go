package desktop

import "testing"

func TestEscapeMarkup(t *testing.T) {
	got := escapeMarkup(`<a href="x">&</a>`)
	if got != `&lt;a href="x"&gt;&amp;&lt;/a&gt;` {
		t.Fatalf("%q", got)
	}
}

func TestNotifyWithoutSessionBusIsNoop(t *testing.T) {
	t.Setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/countersign-test")
	closeFn := Notify(Notice{Summary: "x", Body: "y"})
	closeFn()
	closeFn()
}
