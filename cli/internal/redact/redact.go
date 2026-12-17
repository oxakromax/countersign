// Package redact implements a streaming writer that replaces occurrences of
// secret values (and sufficiently long lines of multiline secrets) with
// "[oculto]". It retains only at most len(longest pattern)-1 bytes between
// writes and never resolves a short match while a longer pattern starting at
// the same or an earlier position could still complete.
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
	add := func(s string, minLen int) {
		if s == "" || len(s) < minLen {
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
		raw := string(secret)
		add(raw, 4)
		if trimmed := strings.TrimSpace(raw); trimmed != raw {
			add(trimmed, 3)
		}
		for _, line := range strings.Split(raw, "\n") {
			line = strings.TrimSuffix(line, "\r")
			if len(line) >= 8 {
				add(line, 8)
			}
			if trimmed := strings.TrimSpace(line); trimmed != line {
				add(trimmed, 3)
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

type pattern struct {
	b  []byte
	pi []int
}

func prefixFunction(p []byte) []int {
	pi := make([]int, len(p))
	for i := 1; i < len(p); i++ {
		j := pi[i-1]
		for j > 0 && p[i] != p[j] {
			j = pi[j-1]
		}
		if p[i] == p[j] {
			j++
		}
		pi[i] = j
	}
	return pi
}

type Writer struct {
	dst      io.Writer
	patterns []pattern
	maxLen   int
	buf      []byte
	closed   bool
}

// NewWriterMany returns a Writer that hides every pattern from
// PatternsMany(secrets).
func NewWriterMany(dst io.Writer, secrets [][]byte) *Writer {
	raw := PatternsMany(secrets)
	pats := make([]pattern, len(raw))
	maxLen := 0
	for i, p := range raw {
		b := []byte(p)
		pats[i] = pattern{b: b, pi: prefixFunction(b)}
		if len(b) > maxLen {
			maxLen = len(b)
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

// findMatch returns the earliest complete match and, at the same position, the
// longest one. Patterns are sorted longest first.
func (w *Writer) findMatch() (int, int) {
	bestIdx, bestLen := -1, 0
	for _, p := range w.patterns {
		if len(p.b) == 0 {
			continue
		}
		if bestIdx < 0 {
			if idx := bytes.Index(w.buf, p.b); idx >= 0 {
				bestIdx, bestLen = idx, len(p.b)
			}
			continue
		}
		if bestIdx == 0 {
			break
		}
		if idx := bytes.Index(w.buf[:bestIdx], p.b); idx >= 0 {
			bestIdx, bestLen = idx, len(p.b)
		}
	}
	return bestIdx, bestLen
}

// longestProperPrefixSuffix returns the largest k < len(pat) such that
// buf ends with pat[:k]. It uses the KMP prefix function and only scans the
// supplied tail (which must cover at least maxLen-1 bytes).
func longestProperPrefixSuffix(tail, pat []byte, pi []int) int {
	q := 0
	for _, c := range tail {
		for q > 0 && pat[q] != c {
			q = pi[q-1]
		}
		if pat[q] == c {
			q++
		}
		if q == len(pat) {
			q = pi[q-1]
		}
	}
	return q
}

// earliestPotential returns the earliest position in buf where a partial
// pattern could still complete with future bytes, or -1 if none.
func (w *Writer) earliestPotential() int {
	if w.maxLen <= 1 || len(w.buf) == 0 {
		return -1
	}
	tailLen := w.maxLen - 1
	if tailLen > len(w.buf) {
		tailLen = len(w.buf)
	}
	tail := w.buf[len(w.buf)-tailLen:]
	base := len(w.buf) - tailLen
	best := -1
	for _, p := range w.patterns {
		if len(p.b) == 0 {
			continue
		}
		k := longestProperPrefixSuffix(tail, p.b, p.pi)
		if k <= 0 || k >= len(p.b) {
			continue
		}
		start := base + tailLen - k
		if best < 0 || start < best {
			best = start
			if best == 0 {
				break
			}
		}
	}
	return best
}

func (w *Writer) shrink() {
	if cap(w.buf) > 4*w.maxLen+4096 {
		nb := make([]byte, len(w.buf))
		copy(nb, w.buf)
		w.buf = nb
	}
}

func (w *Writer) drain(final bool) error {
	for {
		mIdx, mLen := w.findMatch()
		if mIdx >= 0 {
			if !final {
				if pIdx := w.earliestPotential(); pIdx >= 0 && pIdx <= mIdx {
					// A longer/earlier pattern could still complete.
					w.shrink()
					return nil
				}
			}
			if mIdx > 0 {
				if err := writeAll(w.dst, w.buf[:mIdx]); err != nil {
					return err
				}
			}
			if err := writeAll(w.dst, []byte(Replacement)); err != nil {
				return err
			}
			w.buf = w.buf[mIdx+mLen:]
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
		pIdx := w.earliestPotential()
		if pIdx < 0 {
			if len(w.buf) > 0 {
				if err := writeAll(w.dst, w.buf); err != nil {
					return err
				}
				w.buf = nil
			}
			return nil
		}
		if pIdx > 0 {
			if err := writeAll(w.dst, w.buf[:pIdx]); err != nil {
				return err
			}
			w.buf = append(w.buf[:0], w.buf[pIdx:]...)
		}
		w.shrink()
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
