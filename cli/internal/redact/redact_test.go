package redact

import (
	"bytes"
	"slices"
	"strings"
	"testing"
)

func redactAll(secret []byte, chunks ...[]byte) string {
	return redactMany([][]byte{secret}, chunks...)
}

func redactMany(secrets [][]byte, chunks ...[]byte) string {
	var out bytes.Buffer
	w := NewWriterMany(&out, secrets)
	for _, c := range chunks {
		if _, err := w.Write(c); err != nil {
			panic(err)
		}
	}
	if err := w.Close(); err != nil {
		panic(err)
	}
	return out.String()
}

func TestEverySingleSplit(t *testing.T) {
	secret := []byte("SECRETO-falso-12345")
	input := []byte("A" + string(secret) + "B")
	for split := 0; split <= len(input); split++ {
		got := redactAll(secret, input[:split], input[split:])
		if got != "A[oculto]B" {
			t.Fatalf("split %d: got %q", split, got)
		}
	}
}

func TestByteByByte(t *testing.T) {
	secret := []byte("SECRETO-falso-12345")
	input := []byte("pre-" + string(secret) + "-mid-" + string(secret) + "-post")
	chunks := make([][]byte, 0, len(input))
	for i := range input {
		chunks = append(chunks, input[i:i+1])
	}
	got := redactAll(secret, chunks...)
	want := "pre-[oculto]-mid-[oculto]-post"
	if got != want {
		t.Fatalf("got %q want %q", got, want)
	}
}

func TestEveryPartition(t *testing.T) {
	secret := []byte("abcd1234")
	input := []byte("x" + string(secret) + "y")
	n := len(input)
	for mask := 0; mask < 1<<(n-1); mask++ {
		var chunks [][]byte
		start := 0
		for i := 0; i < n-1; i++ {
			if mask&(1<<i) != 0 {
				chunks = append(chunks, input[start:i+1])
				start = i + 1
			}
		}
		chunks = append(chunks, input[start:])
		got := redactAll(secret, chunks...)
		if got != "x[oculto]y" {
			t.Fatalf("mask %b chunks %q: got %q", mask, chunks, got)
		}
	}
}

func TestNoMatchAndBoundary(t *testing.T) {
	secret := []byte("abcdefgh")
	cases := []struct {
		input string
		want  string
	}{
		{"", ""},
		{"abcdefg", "abcdefg"},
		{"abcdefgx", "abcdefgx"},
		{"xabcdefg", "xabcdefg"},
		{"abcdefgh", "[oculto]"},
		{"xabcdefghy", "x[oculto]y"},
		{"abcdefghabcdefgh", "[oculto][oculto]"},
		{"aaaaabcdefgh", "aaaa[oculto]"},
	}
	for _, tc := range cases {
		got := redactAll(secret, []byte(tc.input))
		if got != tc.want {
			t.Errorf("%q: got %q want %q", tc.input, got, tc.want)
		}
	}
}

func TestMultilineLines(t *testing.T) {
	secret := []byte("linea-uno-12345\nlinea-dos-67890\ncorta")
	input := []byte("linea-uno-12345|linea-dos-67890|corta|linea-uno-12345")
	want := "[oculto]|[oculto]|corta|[oculto]"
	if got := redactAll(secret, input); got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	// A line shorter than 8 characters is not hidden on its own.
	if got := redactAll(secret, []byte("corta")); got != "corta" {
		t.Fatalf("línea corta alterada: %q", got)
	}
	// The complete multiline secret is always hidden as one pattern.
	full := []byte("pre-" + string(secret) + "-post")
	if got := redactAll(secret, full); got != "pre-[oculto]-post" {
		t.Fatalf("secreto completo: %q", got)
	}
	// CRLF lines hide the line without the carriage return.
	crlf := []byte("linea-crlf-12345\r\nlinea-crlf-67890")
	if got := redactAll(crlf, []byte("linea-crlf-12345\nlinea-crlf-67890")); !strings.Contains(got, "[oculto]") || strings.Contains(got, "linea-crlf") {
		t.Fatalf("CRLF no ocultado: %q", got)
	}
}

func TestShortSecretNotHidden(t *testing.T) {
	for _, s := range []string{"", "a", "ab", "abc"} {
		if got := redactAll([]byte(s), []byte("abc-"+s)); got != "abc-"+s {
			t.Fatalf("secreto corto %q fue alterado: %q", s, got)
		}
		if len(Patterns([]byte(s))) != 0 {
			t.Fatalf("patrones para secreto corto %q", s)
		}
	}
	if got := redactAll([]byte("abcd"), []byte("xabcdy")); got != "x[oculto]y" {
		t.Fatalf("secreto de 4 no ocultado: %q", got)
	}
}

type countingWriter struct {
	writes []int
	buf    bytes.Buffer
}

func (c *countingWriter) Write(p []byte) (int, error) {
	c.writes = append(c.writes, len(p))
	return c.buf.Write(p)
}

func TestBoundedBuffering(t *testing.T) {
	secret := []byte("SECRETO-falso-12345")
	dst := &countingWriter{}
	w := NewWriter(dst, secret)
	input := bytes.Repeat([]byte("x"), 100000)
	if _, err := w.Write(input); err != nil {
		t.Fatal(err)
	}
	keep := MaxBuffered(secret)
	if len(w.buf) > keep {
		t.Fatalf("buf retiene %d bytes, máximo esperado %d", len(w.buf), keep)
	}
	emitted := dst.buf.Len()
	if emitted < len(input)-keep {
		t.Fatalf("emitió solo %d de %d bytes antes de Close", emitted, len(input))
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if dst.buf.Len() != len(input) {
		t.Fatalf("salida total %d != %d", dst.buf.Len(), len(input))
	}
}

func TestWriteAfterClose(t *testing.T) {
	var out bytes.Buffer
	w := NewWriter(&out, []byte("abcd"))
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("x")); err == nil {
		t.Fatal("escritura tras Close aceptada")
	}
}

func TestMultipleOverlappingSecretsAllCuts(t *testing.T) {
	secrets := [][]byte{
		[]byte("SECRETO-FINAL"),
		[]byte("INICIO-SECRETO-FINAL"),
		[]byte("OTRO-1234"),
	}
	input := []byte("INICIO-SECRETO-FINAL|SECRETO-FINAL|OTRO-1234")
	want := "[oculto]|[oculto]|[oculto]"
	// Todos los cortes en dos mitades.
	for split := 0; split <= len(input); split++ {
		if got := redactMany(secrets, input[:split], input[split:]); got != want {
			t.Fatalf("split %d: got %q want %q", split, got, want)
		}
	}
	// Byte a byte.
	chunks := make([][]byte, 0, len(input))
	for i := range input {
		chunks = append(chunks, input[i:i+1])
	}
	if got := redactMany(secrets, chunks...); got != want {
		t.Fatalf("byte a byte: got %q want %q", got, want)
	}
	// El secreto más largo contiene al corto como prefijo: debe ocultarse
	// entero, sin dejar restos del sufijo.
	prefixCases := [][]byte{
		[]byte("SECRETO-FINAL-ABCD"),
		[]byte("SECRETO-FINAL"),
	}
	if got := redactMany(prefixCases, []byte("xSECRETO-FINAL-ABCDy")); got != "x[oculto]y" {
		t.Fatalf("contención por prefijo: %q", got)
	}
	if got := redactMany(prefixCases, []byte("xSECRETO-FINALy")); got != "x[oculto]y" {
		t.Fatalf("secreto corto suelto: %q", got)
	}
}

func TestPrefixSecretDoesNotLeakAcrossCuts(t *testing.T) {
	secrets := [][]byte{[]byte("token"), []byte("token12345")}
	input := []byte("token12345")
	// Cada corte posible en dos mitades.
	for split := 0; split <= len(input); split++ {
		if got := redactMany(secrets, input[:split], input[split:]); got != "[oculto]" {
			t.Fatalf("split %d: got %q", split, got)
		}
	}
	// Byte a byte.
	chunks := make([][]byte, 0, len(input))
	for i := range input {
		chunks = append(chunks, input[i:i+1])
	}
	if got := redactMany(secrets, chunks...); got != "[oculto]" {
		t.Fatalf("byte a byte: got %q", got)
	}
	// Todas las particiones posibles (cortes en cada frontera).
	n := len(input)
	for mask := 0; mask < 1<<(n-1); mask++ {
		var parts [][]byte
		start := 0
		for i := 0; i < n-1; i++ {
			if mask&(1<<i) != 0 {
				parts = append(parts, input[start:i+1])
				start = i + 1
			}
		}
		parts = append(parts, input[start:])
		if got := redactMany(secrets, parts...); got != "[oculto]" {
			t.Fatalf("máscara %b: got %q", mask, got)
		}
	}
	// El corto suelto sí se oculta, y el largo no deja restos.
	if got := redactMany(secrets, []byte("xtokeny")); got != "x[oculto]y" {
		t.Fatalf("corto suelto: %q", got)
	}
	if got := redactMany(secrets, []byte("pre-token12345-post")); got != "pre-[oculto]-post" {
		t.Fatalf("largo con texto: %q", got)
	}
}

func TestTrimmedSecretVersions(t *testing.T) {
	// Espacios y saltos de línea al principio/final se ocultan también sin ellos.
	secret := []byte("  \n token12345 \n ")
	trimmed := []byte("token12345")
	for split := 0; split <= len(trimmed); split++ {
		if got := redactAll(secret, trimmed[:split], trimmed[split:]); got != "[oculto]" {
			t.Fatalf("recortado split %d: got %q", split, got)
		}
	}
	if got := redactAll(secret, secret); got != "[oculto]" {
		t.Fatalf("original: %q", got)
	}
	// Recortes de 0, 1 o 2 caracteres no se tapan.
	for _, tc := range []struct {
		secret string
		out    string
	}{
		{" ab ", "ab"},
		{" a ", "a"},
		{"  a  ", "a"},
		{"  ab  ", "ab"},
		{"   ", " "},
		{"   \n  ", ""},
	} {
		got := redactAll([]byte(tc.secret), []byte(tc.out))
		if tc.out != "" && got != tc.out {
			t.Errorf("secreto %q tapó %q", tc.secret, tc.out)
		}
		if tc.out == "" {
			// Nada que emitir; el secreto recortado vacío no es patrón.
			for _, p := range Patterns([]byte(tc.secret)) {
				if p == "" {
					t.Fatal("patrón vacío")
				}
			}
		}
	}
	// Un recorte de 3 caracteres sí se tapa.
	if got := redactAll([]byte(" abc "), []byte("abc")); got != "[oculto]" {
		t.Fatalf("recorte de 3: %q", got)
	}
	// Un secreto de menos de 4 no se oculta; el recorte de 2 tampoco.
	if got := redactAll([]byte(" ab "), []byte(" ab ")); got != "[oculto]" {
		t.Fatalf("secreto original de 4 alterado: %q", got)
	}
	if got := redactAll([]byte(" abc"), []byte("abc")); got != "[oculto]" {
		t.Fatalf("recorte de 3 de un secreto de 4: %q", got)
	}
}

func TestMultipleSecretsMultilineAndShort(t *testing.T) {
	secrets := [][]byte{
		[]byte("linea-uno-12345\nlinea-dos-67890"),
		[]byte("abc"),
		[]byte("otro-secreto-largo"),
	}
	input := []byte("linea-uno-12345|linea-dos-67890|abc|otro-secreto-largo")
	want := "[oculto]|[oculto]|abc|[oculto]"
	if got := redactMany(secrets, input); got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	if MaxBufferedMany(secrets) < 19 {
		t.Fatalf("max buffer inesperado: %d", MaxBufferedMany(secrets))
	}
}

func TestShortIndentedLinesAreNotPatterns(t *testing.T) {
	got := PatternsMany([][]byte{[]byte("{\n  abc\n    clave-falsa-larga\n}")})
	for _, p := range got {
		if p == "abc" {
			t.Fatal("una línea corta no debe ocultarse por separado")
		}
	}
	if !slices.Contains(got, "clave-falsa-larga") {
		t.Fatalf("falta la línea larga sin sangría: %q", got)
	}
}
