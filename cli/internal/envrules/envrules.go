// Package envrules classifies dangerous environment variable names and
// sanitizes the environment inherited by child commands.
package envrules

import (
	"path/filepath"
	"strings"
	"unicode"
)

var dangerousExact = map[string]bool{
	"PATH":              true,
	"ENV":               true,
	"IFS":               true,
	"BASH_ENV":          true,
	"NODE_OPTIONS":      true,
	"NODE_PATH":         true,
	"SHELLOPTS":         true,
	"BASHOPTS":          true,
	"PS4":               true,
	"PROMPT_COMMAND":    true,
	"GIT_SSH":           true,
	"GIT_SSH_COMMAND":   true,
	"GIT_EXEC_PATH":     true,
	"GIT_TEMPLATE_DIR":  true,
	"GIT_CONFIG":        true,
	"GIT_CONFIG_GLOBAL": true,
	"GIT_CONFIG_SYSTEM": true,
	"GIT_PROXY_COMMAND": true,
	"PERL5OPT":          true,
	"PERL5LIB":          true,
	"RUBYOPT":           true,
	"RUBYLIB":           true,
	"JAVA_TOOL_OPTIONS": true,
	"_JAVA_OPTIONS":     true,
	"JDK_JAVA_OPTIONS":  true,
	"GCONV_PATH":        true,
	"LOCPATH":           true,
	"NLSPATH":           true,
	"HOSTALIASES":       true,
	"RESOLV_HOST_CONF":  true,
	"GLIBC_TUNABLES":    true,
}

var dangerousPrefixes = []string{
	"LD_",
	"DYLD_",
	"PYTHON",
	"GIT_SSH",
	"GIT_CONFIG",
	"BASH_FUNC_",
	"MALLOC_",
	"OPENSSL_",
	"PERL_",
	"RUBY_",
	"NODE_",
	"NPM_CONFIG_",
	"YARN_",
	"PNPM_",
}

// IsDangerousName reports whether name must not be accepted as a destination
// or inherited by a child command.
func IsDangerousName(name string) bool {
	upper := strings.ToUpper(name)
	if upper == "NODE_AUTH_TOKEN" || upper == "YARN_NPM_AUTH_TOKEN" {
		return false
	}
	if dangerousExact[upper] {
		return true
	}
	for _, prefix := range dangerousPrefixes {
		if strings.HasPrefix(upper, prefix) {
			return true
		}
	}
	return false
}

// printable keeps an inherited name from writing control sequences to the terminal.
func printable(name string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsPrint(r) {
			return r
		}
		return '?'
	}, name)
}

func sanitizePath(value string) (string, bool) {
	parts := strings.Split(value, ":")
	kept := make([]string, 0, len(parts))
	for _, p := range parts {
		if p == "" || !filepath.IsAbs(p) {
			continue
		}
		kept = append(kept, p)
	}
	if len(kept) == len(parts) {
		return value, false
	}
	return strings.Join(kept, ":"), true
}

// SanitizeInherited removes dangerous variables from environ and cleans PATH.
// PATH, NODE_ENV and PNPM_HOME are kept. It returns the cleaned environment,
// the names of removed variables (without values), and whether PATH changed.
func SanitizeInherited(environ []string) (clean []string, removed []string, pathChanged bool) {
	clean = make([]string, 0, len(environ))
	seenRemoved := make(map[string]bool)
	for _, kv := range environ {
		name, value, hasValue := strings.Cut(kv, "=")
		switch name {
		case "PATH":
			if hasValue {
				newPath, changed := sanitizePath(value)
				if changed {
					pathChanged = true
					// An empty PATH would make some programs search the current directory.
					if newPath != "" {
						clean = append(clean, "PATH="+newPath)
					}
				} else {
					clean = append(clean, kv)
				}
			} else {
				clean = append(clean, kv)
			}
			continue
		case "NODE_ENV", "PNPM_HOME":
			clean = append(clean, kv)
			continue
		}
		if IsDangerousName(name) {
			if !seenRemoved[name] {
				seenRemoved[name] = true
				removed = append(removed, printable(name))
			}
			continue
		}
		clean = append(clean, kv)
	}
	return clean, removed, pathChanged
}
