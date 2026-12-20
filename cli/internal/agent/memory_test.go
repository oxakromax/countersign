package agent

import (
	"errors"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func TestMemoryLookupAndPartial(t *testing.T) {
	now := time.Now()
	m := newMemoryStore(func() time.Time { return now })
	inputs := []protocol.Input{
		{Name: "A", Type: typeSecret, Saved: "token"},
		{Name: "B", Type: typeText, Saved: ""},
	}
	if err := m.Remember("mb", inputs, []string{"v1", "ignorado"}, now.Add(time.Hour)); err != nil {
		t.Fatalf("remember: %v", err)
	}
	count, names := m.Snapshot()
	if count != 1 || len(names) != 1 || names[0] != "token" {
		t.Fatalf("snapshot inesperado: count=%d names=%v", count, names)
	}
	got, ok, err := m.Lookup("mb", []protocol.Input{{Name: "A", Type: typeSecret, Saved: "token"}})
	if err != nil || !ok || len(got) != 1 || got[0] != "v1" {
		t.Fatalf("lookup debió encontrar el valor")
	}
	// Un input sin Saved o ausente nunca devuelve resultado parcial.
	if _, ok, _ := m.Lookup("mb", []protocol.Input{
		{Name: "A", Type: typeSecret, Saved: "token"},
		{Name: "B", Type: typeSecret, Saved: "otro"},
	}); ok {
		t.Fatalf("lookup parcial no debe devolver ok=true")
	}
	if _, ok, _ := m.Lookup("mb", []protocol.Input{
		{Name: "A", Type: typeSecret, Saved: "token"},
		{Name: "B", Type: typeSecret, Saved: ""},
	}); ok {
		t.Fatalf("input sin Saved no debe devolver ok=true")
	}
	if _, ok, _ := m.Lookup("otro", []protocol.Input{{Name: "A", Type: typeSecret, Saved: "token"}}); ok {
		t.Fatalf("otro buzón no debe ver valores")
	}
}

func TestMemoryTypeCompatibility(t *testing.T) {
	now := time.Now()
	m := newMemoryStore(func() time.Time { return now })
	in := []protocol.Input{
		{Name: "S", Type: typeSecret, Saved: "secreta"},
		{Name: "T", Type: typeText, Saved: "visible"},
	}
	if err := m.Remember("mb", in, []string{"sv", "tv"}, now.Add(time.Hour)); err != nil {
		t.Fatalf("remember: %v", err)
	}
	// secret nunca llena text.
	if _, ok, _ := m.Lookup("mb", []protocol.Input{{Name: "X", Type: typeText, Saved: "secreta"}}); ok {
		t.Fatalf("un valor secret no debe llenar un campo text")
	}
	// text sí llena secret.
	got, ok, err := m.Lookup("mb", []protocol.Input{{Name: "X", Type: typeSecret, Saved: "visible"}})
	if err != nil || !ok || len(got) != 1 || got[0] != "tv" {
		t.Fatalf("un valor text debe llenar un campo secret")
	}
}

func TestMemoryExpiryBounds(t *testing.T) {
	now := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	m := newMemoryStore(func() time.Time { return now })
	in := []protocol.Input{{Name: "A", Type: typeSecret, Saved: "x"}}
	if err := m.Remember("mb", in, []string{"v"}, now.Add(-time.Second)); !errors.Is(err, ErrExpired) {
		t.Fatalf("vencimiento pasado debió rechazarse")
	}
	if err := m.Remember("mb", in, []string{"v"}, now.Add(8*time.Hour+time.Second)); !errors.Is(err, ErrExpired) {
		t.Fatalf("vencimiento a más de 8 h debió rechazarse")
	}
	if err := m.Remember("mb", in, []string{"v"}, now.Add(8*time.Hour)); err != nil {
		t.Fatalf("8 h exactas deben aceptarse")
	}
}

func TestMemoryExpiryTimerDeletes(t *testing.T) {
	m := newMemoryStore(time.Now)
	in := []protocol.Input{{Name: "A", Type: typeSecret, Saved: "x"}}
	if err := m.Remember("mb", in, []string{"v"}, time.Now().Add(40*time.Millisecond)); err != nil {
		t.Fatalf("remember: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		_, ok, _ := m.Lookup("mb", in)
		if !ok {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("el valor no venció a tiempo")
		}
		time.Sleep(10 * time.Millisecond)
	}
	count, _ := m.Snapshot()
	if count != 0 {
		t.Fatalf("quedaron valores tras vencer")
	}
}

func TestMemoryForgetByMailboxAndZeroes(t *testing.T) {
	now := time.Now()
	m := newMemoryStore(func() time.Time { return now })
	in := []protocol.Input{{Name: "A", Type: typeSecret, Saved: "x"}}
	exp := now.Add(time.Hour)
	if err := m.Remember("mb1", in, []string{"uno"}, exp); err != nil {
		t.Fatal(err)
	}
	if err := m.Remember("mb2", in, []string{"dos"}, exp); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	buf := m.boxes["mb1"]["x"].value
	m.mu.Unlock()
	m.Forget("mb1")
	for _, b := range buf {
		if b != 0 {
			t.Fatalf("el buffer borrado no quedó en ceros")
		}
	}
	if _, ok, _ := m.Lookup("mb1", in); ok {
		t.Fatalf("mb1 debió olvidarse")
	}
	if got, ok, _ := m.Lookup("mb2", in); !ok || len(got) != 1 || got[0] != "dos" {
		t.Fatalf("mb2 no debió olvidarse")
	}
	m.Forget("")
	count, _ := m.Snapshot()
	if count != 0 {
		t.Fatalf("Forget vacío debió borrar todo")
	}
}

func TestMemoryRememberRejectsInvalid(t *testing.T) {
	now := time.Now()
	m := newMemoryStore(func() time.Time { return now })
	exp := now.Add(time.Hour)
	if err := m.Remember("", []protocol.Input{{Type: typeSecret, Saved: "x"}}, []string{"v"}, exp); !errors.Is(err, ErrInvalid) {
		t.Fatalf("buzón vacío debió rechazarse")
	}
	if err := m.Remember("mb", []protocol.Input{{Type: typeSecret, Saved: "x"}}, []string{"v", "extra"}, exp); !errors.Is(err, ErrInvalid) {
		t.Fatalf("largo distinto debió rechazarse")
	}
	if err := m.Remember("mb", []protocol.Input{{Type: typeSecret, Saved: ""}}, []string{"v"}, exp); !errors.Is(err, ErrInvalid) {
		t.Fatalf("sin inputs con Saved debió rechazarse")
	}
	if err := m.Remember("mb", []protocol.Input{{Type: typeText, Saved: "MAL"}}, []string{"v"}, exp); !errors.Is(err, ErrInvalid) {
		t.Fatalf("nombre saved inválido debió rechazarse")
	}
	if err := m.Remember("mb", []protocol.Input{{Type: "otro", Saved: "x"}}, []string{"v"}, exp); !errors.Is(err, ErrInvalid) {
		t.Fatalf("tipo inválido debió rechazarse")
	}
}
