// Package redact implements a streaming writer that replaces occurrences of
// secret values (and sufficiently long lines of multiline secrets) with
// "[oculto]". It retains only at most len(longest pattern)-1 bytes between
// writes.
package redact

import (
	"bytes"
	"errors"
	"io"
	"sort"
	"strings"
)

const Replacement = "[oculto]"

// PatternsMany returns the byte strings that must be hidden for all secrets.
// Secrets shorter than 4 bytes are not hidden at all (the caller warns).
// For multiline secrets, each line of 8 or more bytes is also hidden. Patterns
// are sorted longest first so a secret contained in another is fully hidden.
func PatternsMany(secrets [][]byte) []string {
	seen := make(map[string]struct{})
	add := func(s string) {
		if s == "" || len(s) < 4 {
			return
		}
		if _, ok := seen[s]; ok {
			return
		}
		seen[s] = struct{}{}
	}
	for _, secret := range secrets {
		if len(secret) < 4 {
			continue
		}
		add(string(secret))
		for _, line := range strings.Split(string(secret), "\n") {
			line = strings.TrimSuffix(line, "\r")
			if len(line) >= 8 {
				add(line)
			}
		}
	}
	out := make([]string, 0, len(seen))
	for s := range seen {
		out = append(out, s)
	}
	sort.Slice(out, func(i, j int) bool {
		if len(out[i]) != len(out[j]) {
			return len(out[i]) > len(out[j])
		}
		return out[i] < out[j]
	})
	return out
}

// Patterns returns the patterns for a single secret.
func Patterns(secret []byte) []string { return PatternsMany([][]byte{secret}) }

type Writer struct {
	dst      io.Writer
	patterns [][]byte
	maxLen   int
	buf      []byte
	closed   bool
}

// NewWriterMany returns a Writer that hides every pattern from
// PatternsMany(secrets).
func NewWriterMany(dst io.Writer, secrets [][]byte) *Writer {
	raw := PatternsMany(secrets)
	pats := make([][]byte, len(raw))
	maxLen := 0
	for i, p := range raw {
		pats[i] = []byte(p)
		if len(p) > maxLen {
			maxLen = len(p)
		}
	}
	return &Writer{dst: dst, patterns: pats, maxLen: maxLen}
}

// NewWriter returns a Writer that hides every pattern from Patterns(secret).
func NewWriter(dst io.Writer, secret []byte) *Writer {
	return NewWriterMany(dst, [][]byte{secret})
}

func writeAll(w io.Writer, p []byte) error {
	for len(p) > 0 {
		n, err := w.Write(p)
		if n > 0 {
			p = p[n:]
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

func (w *Writer) drain(final bool) error {
	for {
		bestIdx, bestLen := -1, 0
		for _, pat := range w.patterns {
			idx := bytes.Index(w.buf, pat)
			if idx < 0 {
				continue
			}
			if bestIdx < 0 || idx < bestIdx || (idx == bestIdx && len(pat) > bestLen) {
				bestIdx, bestLen = idx, len(pat)
			}
		}
		if bestIdx >= 0 {
			if bestIdx > 0 {
				if err := writeAll(w.dst, w.buf[:bestIdx]); err != nil {
					return err
				}
			}
			if err := writeAll(w.dst, []byte(Replacement)); err != nil {
				return err
			}
			w.buf = w.buf[bestIdx+bestLen:]
			continue
		}
		if final {
			if len(w.buf) > 0 {
				if err := writeAll(w.dst, w.buf); err != nil {
					return err
				}
				w.buf = nil
			}
			return nil
		}
		keep := w.maxLen - 1
		if keep < 0 {
			keep = 0
		}
		if len(w.buf) > keep {
			n := len(w.buf) - keep
			if err := writeAll(w.dst, w.buf[:n]); err != nil {
				return err
			}
			w.buf = append(w.buf[:0], w.buf[n:]...)
		}
		// Do not keep a huge backing array alive after a big write.
		if cap(w.buf) > 4*w.maxLen+4096 {
			nb := make([]byte, len(w.buf))
			copy(nb, w.buf)
			w.buf = nb
		}
		return nil
	}
}

// Write consumes p, emitting every byte that cannot be the start of a future
// match. It may retain at most len(longest pattern)-1 bytes.
func (w *Writer) Write(p []byte) (int, error) {
	if w.closed {
		return 0, errors.New("escritura sobre un ocultador cerrado")
	}
	if len(p) == 0 {
		return 0, nil
	}
	// Process large writes in bounded pieces to avoid holding the whole chunk.
	const chunk = 32 * 1024
	consumed := 0
	for len(p) > 0 {
		n := len(p)
		if n > chunk {
			n = chunk
		}
		w.buf = append(w.buf, p[:n]...)
		if err := w.drain(false); err != nil {
			return consumed, err
		}
		consumed += n
		p = p[n:]
	}
	return consumed, nil
}

// Close flushes any retained tail.
func (w *Writer) Close() error {
	if w.closed {
		return nil
	}
	w.closed = true
	return w.drain(true)
}

// MaxBuffered reports the maximum number of bytes retained between writes for
// a single secret (used by tests to assert bounded buffering).
func MaxBuffered(secret []byte) int {
	if p := Patterns(secret); len(p) > 0 {
		return len(p[0]) - 1
	}
	return 0
}

// MaxBufferedMany is like MaxBuffered for several secrets.
func MaxBufferedMany(secrets [][]byte) int {
	if p := PatternsMany(secrets); len(p) > 0 {
		return len(p[0]) - 1
	}
	return 0
}

// PatternCount is exposed for tests.
func PatternCount(secret []byte) int { return len(Patterns(secret)) }
