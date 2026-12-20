package envrules

import (
	"reflect"
	"testing"
)

func TestSanitizeInheritedOnWindows(t *testing.T) {
	clean, removed, changed := SanitizeInherited([]string{
		`=C:=C:\trabajo`,
		`Path=C:\Windows\system32;;relativo;\sin-unidad;"C:\con;punto y coma";C:\Program Files\nodejs`,
		`node_options=--require malo`,
		`Node_Env=produccion`,
		`ComSpec=C:\Windows\system32\cmd.exe`,
		`PATHEXT=.COM;.EXE`,
	})
	want := []string{
		`=C:=C:\trabajo`,
		`Path=C:\Windows\system32;"C:\con;punto y coma";C:\Program Files\nodejs`,
		`Node_Env=produccion`,
		`ComSpec=C:\Windows\system32\cmd.exe`,
		`PATHEXT=.COM;.EXE`,
	}
	if !changed || !reflect.DeepEqual(clean, want) {
		t.Fatalf("clean=%q (cambió %v), quiero %q", clean, changed, want)
	}
	if !reflect.DeepEqual(removed, []string{"node_options"}) {
		t.Fatalf("removed=%q", removed)
	}

	intact := []string{`Path=C:\Windows\system32;C:\Windows`}
	if clean, _, changed := SanitizeInherited(intact); changed || !reflect.DeepEqual(clean, intact) {
		t.Fatalf("cambió un Path correcto: %q", clean)
	}
}
