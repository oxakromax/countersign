package cli

import (
	"errors"
	"strings"
)

var dangerousEnvExact = map[string]bool{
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

var dangerousEnvPrefixes = []string{
	"LD_",
	"DYLD_",
	"PYTHON",
	"GIT_SSH",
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

func validEnvIdentifier(name string) bool {
	if name == "" {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		isLetter := c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '_'
		isDigit := c >= '0' && c <= '9'
		if i == 0 {
			if !isLetter {
				return false
			}
		} else if !isLetter && !isDigit {
			return false
		}
	}
	return true
}

func validateEnvName(name string) error {
	if !validEnvIdentifier(name) {
		return errors.New("nombre de variable de entorno inválido")
	}
	upper := strings.ToUpper(name)
	if dangerousEnvExact[upper] {
		return errors.New("nombre de variable de entorno peligroso o no permitido")
	}
	for _, prefix := range dangerousEnvPrefixes {
		if strings.HasPrefix(upper, prefix) {
			return errors.New("nombre de variable de entorno peligroso o no permitido")
		}
	}
	return nil
}
