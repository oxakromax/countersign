//go:build linux

package cli

import (
	"strings"
	"testing"
)

// Los subprocesos de prueba corren con las dependencias de producción: no
// deben ver la sesión real del escritorio (agente, D-Bus, pantalla).
func TestHelperEnvDoesNotReachRealSession(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", "/run/user/real")
	t.Setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/real/bus")
	t.Setenv("DISPLAY", ":0")
	t.Setenv("WAYLAND_DISPLAY", "wayland-0")
	home := t.TempDir()
	for name, env := range map[string][]string{
		"helperEnv": helperEnv(home, helperKeyring{}, []string{"estado"}),
		"ptyEnv":    ptyEnv(home, []string{"estado"}),
	} {
		seen := map[string]int{}
		for _, kv := range env {
			key, value, _ := strings.Cut(kv, "=")
			if isSessionVar(key) {
				seen[key]++
				if strings.Contains(value, "/run/user/real") || value == ":0" || value == "wayland-0" {
					t.Errorf("%s hereda la sesión real: %s", name, kv)
				}
			}
		}
		for _, key := range []string{"XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"} {
			if seen[key] != 1 {
				t.Errorf("%s: %s aparece %d veces, quiero 1", name, key, seen[key])
			}
		}
	}
}
