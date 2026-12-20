package envrules

import (
	"reflect"
	"runtime"
	"testing"
)

func TestDangerousNames(t *testing.T) {
	dangerous := []string{
		"PATH", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES", "BASH_ENV", "ENV", "IFS",
		"NODE_OPTIONS", "PYTHONPATH", "GIT_SSH_COMMAND", "GIT_CONFIG",
		"GIT_CONFIG_COUNT", "GIT_CONFIG_GLOBAL", "GIT_PROXY_COMMAND",
		"BASH_FUNC_x%%", "NPM_CONFIG_NODE_OPTIONS", "PNPM_HOME", "NODE_ENV",
	}
	for _, name := range dangerous {
		if !IsDangerousName(name) {
			t.Errorf("%q debería ser peligroso", name)
		}
	}
	allowed := []string{"NODE_AUTH_TOKEN", "YARN_NPM_AUTH_TOKEN", "HOME", "MY_TOKEN"}
	for _, name := range allowed {
		if IsDangerousName(name) {
			t.Errorf("%q no debería ser peligroso", name)
		}
	}
}

func TestDestinationsCannotReplaceTheWindowsSystem(t *testing.T) {
	for _, name := range []string{"ComSpec", "PATHEXT", "windir", "PATH"} {
		if !IsDangerousDestination(name) {
			t.Errorf("%q debería rechazarse como destino", name)
		}
	}
	if IsDangerousName("ComSpec") || IsDangerousDestination("TOKEN") {
		t.Error("ComSpec se hereda y TOKEN se acepta")
	}
}

func TestSanitizeInherited(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("rutas de Unix; ver envrules_windows_test.go")
	}
	clean, removed, pathChanged := SanitizeInherited([]string{
		"PATH=/usr/bin::relativo:bin:/bin",
		"LD_PRELOAD=malo",
		"BASH_FUNC_x%%=() { :; }",
		"GIT_CONFIG_COUNT=1",
		"GIT_PROXY_COMMAND=/tmp/proxy",
		"NODE_ENV=produccion",
		"PNPM_HOME=/tmp/pnpm",
		"NODE_AUTH_TOKEN=tok",
		"YARN_NPM_AUTH_TOKEN=tok2",
		"KEEP=ok",
	})
	want := []string{
		"PATH=/usr/bin:/bin",
		"NODE_ENV=produccion",
		"PNPM_HOME=/tmp/pnpm",
		"NODE_AUTH_TOKEN=tok",
		"YARN_NPM_AUTH_TOKEN=tok2",
		"KEEP=ok",
	}
	if !reflect.DeepEqual(clean, want) {
		t.Fatalf("clean=%q, quiero %q", clean, want)
	}
	wantRemoved := []string{"LD_PRELOAD", "BASH_FUNC_x%%", "GIT_CONFIG_COUNT", "GIT_PROXY_COMMAND"}
	if !reflect.DeepEqual(removed, wantRemoved) {
		t.Fatalf("removed=%q, quiero %q", removed, wantRemoved)
	}
	if !pathChanged {
		t.Fatal("no marcó PATH cambiado")
	}
}

func TestPathWithoutAbsoluteEntriesIsDropped(t *testing.T) {
	for _, path := range []string{"", ".", ":", "bin:./x"} {
		clean, _, changed := SanitizeInherited([]string{"PATH=" + path, "A=1"})
		if !changed || len(clean) != 1 || clean[0] != "A=1" {
			t.Errorf("PATH=%q: %q, cambió=%v", path, clean, changed)
		}
	}
}

func TestRemovedNamesArePrintable(t *testing.T) {
	_, removed, _ := SanitizeInherited([]string{"LD_\x1b[8m\nX=1"})
	if len(removed) != 1 || removed[0] != "LD_?[8m?X" {
		t.Errorf("nombres: %q", removed)
	}
}
