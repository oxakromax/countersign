// Package proc inspects /proc to identify which agent (claude, opencode,
// antigravity, codex, ...) asked for a secret or approval by walking parent processes.
package proc

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

var knownAgents = []string{
	"claude",
	"opencode",
	"antigravity",
	"agy",
	"codex",
	"aider",
	"gemini",
	"cursor",
	"copilot",
	"windsurf",
	"openhands",
	"goose",
	"cline",
	"roo",
	"continue",
	"amp",
}

// displayNames maps executables whose name is not the product name.
var displayNames = map[string]string{
	"agy": "antigravity",
}

// shells run command text in their arguments. Paths inside that text say what
// the command touches, not who asked for it, so they are not inspected.
var shells = map[string]bool{
	"sh": true, "bash": true, "dash": true, "zsh": true, "fish": true, "ksh": true,
}

func displayName(agent string) string {
	if name, ok := displayNames[agent]; ok {
		return name
	}
	return agent
}

type procInfo struct {
	comm string
	ppid int
	argv []string
}

func readProc(root string, pid int) (procInfo, bool) {
	dir := filepath.Join(root, strconv.Itoa(pid))
	stat, err := os.ReadFile(filepath.Join(dir, "stat"))
	if err != nil {
		return procInfo{}, false
	}
	s := string(stat)
	open := strings.IndexByte(s, '(')
	close := strings.LastIndexByte(s, ')')
	if open < 0 || close <= open {
		return procInfo{}, false
	}
	info := procInfo{comm: s[open+1 : close]}
	rest := strings.Fields(s[close+1:])
	if len(rest) < 2 {
		return procInfo{}, false
	}
	ppid, err := strconv.Atoi(rest[1])
	if err != nil {
		return procInfo{}, false
	}
	info.ppid = ppid
	if raw, err := os.ReadFile(filepath.Join(dir, "cmdline")); err == nil && len(raw) > 0 {
		for _, part := range strings.Split(string(raw), "\x00") {
			if part != "" {
				info.argv = append(info.argv, part)
			}
		}
	}
	return info, true
}

func base(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return ""
	}
	return strings.ToLower(filepath.Base(s))
}

func matchAgent(info procInfo) string {
	candidates := []string{base(info.comm)}
	if len(info.argv) > 0 {
		candidates = append(candidates, base(info.argv[0]))
	}
	// Include script paths passed to interpreters (e.g. node /usr/bin/claude/cli.js).
	isShell := shells[base(info.comm)]
	for i := 1; !isShell && i < len(info.argv) && i < 4; i++ {
		arg := strings.TrimSpace(info.argv[i])
		if arg == "" || strings.HasPrefix(arg, "-") {
			continue
		}
		for _, part := range strings.Split(arg, "/") {
			candidates = append(candidates, strings.ToLower(part))
		}
	}
	for _, c := range candidates {
		if c == "" {
			continue
		}
		for _, agent := range knownAgents {
			if c == agent {
				return displayName(agent)
			}
			if strings.HasPrefix(c, agent) && len(c) > len(agent) {
				next := c[len(agent)]
				if !(next >= 'a' && next <= 'z' || next >= '0' && next <= '9') {
					return displayName(agent)
				}
			}
		}
	}
	return ""
}

func fallbackName(info procInfo) string {
	if c := base(info.comm); c != "" {
		return c
	}
	if len(info.argv) > 0 {
		return base(info.argv[0])
	}
	return ""
}

// DetectRequester walks the ancestors of pid (not including pid itself) in
// procRoot. It returns the first known agent name found. If none matches, it
// returns the immediate parent's process name, or "" if unavailable.
func DetectRequester(procRoot string, pid int) string {
	if procRoot == "" {
		procRoot = "/proc"
	}
	seen := make(map[int]bool)
	cur := pid
	firstParent := ""
	for i := 0; i < 64; i++ {
		info, ok := readProc(procRoot, cur)
		if !ok {
			break
		}
		parent := info.ppid
		if parent <= 0 || parent == cur || seen[parent] {
			break
		}
		seen[parent] = true
		parentInfo, ok := readProc(procRoot, parent)
		if !ok {
			break
		}
		if firstParent == "" {
			firstParent = fallbackName(parentInfo)
		}
		if agent := matchAgent(parentInfo); agent != "" {
			return agent
		}
		cur = parent
	}
	return firstParent
}
