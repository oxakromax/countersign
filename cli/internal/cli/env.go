package cli

import (
	"errors"
	"regexp"
	"strings"
)

var (
	inputNameRE = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,63}$`)
	savedNameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)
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

func isDangerousName(name string) bool {
	upper := strings.ToUpper(name)
	if upper == "NODE_AUTH_TOKEN" || upper == "YARN_NPM_AUTH_TOKEN" {
		return false
	}
	if dangerousEnvExact[upper] {
		return true
	}
	for _, prefix := range dangerousEnvPrefixes {
		if strings.HasPrefix(upper, prefix) {
			return true
		}
	}
	return false
}

func validateInputName(name string) error {
	if !inputNameRE.MatchString(name) {
		return errors.New("nombre de campo inválido")
	}
	if isDangerousName(name) {
		return errors.New("nombre de campo peligroso o no permitido")
	}
	return nil
}

// validateEnvName is kept for environment-delivered fields; it applies the
// same identifier and dangerous-name rules.
func validateEnvName(name string) error {
	if !inputNameRE.MatchString(name) {
		return errors.New("nombre de variable de entorno inválido")
	}
	if isDangerousName(name) {
		return errors.New("nombre de variable de entorno peligroso o no permitido")
	}
	return nil
}

func validateSavedName(name string) error {
	if !savedNameRE.MatchString(name) {
		return errors.New("nombre de credencial guardada inválido")
	}
	return nil
}
