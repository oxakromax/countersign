package cli

import "testing"

func TestVersion(t *testing.T) {
	for _, arg := range []string{"version", "--version"} {
		res := runCLI(t, []string{arg}, &mockTerminal{}, defaultTestDeps())
		if res.code != ExitOK || res.out != "csign "+Version+"\n" {
			t.Fatalf("%s: %d %q", arg, res.code, res.out)
		}
	}
}

func TestSafeForBatch(t *testing.T) {
	cases := []struct {
		path string
		args []string
		want bool
	}{
		{`C:\bin\git.exe`, []string{`a"&calc`}, true},
		{`C:\bin\npm.cmd`, []string{"run", "build", "--flag=x y"}, true},
		{`C:\bin\npm.cmd`, []string{"install", "x@^1"}, false},
		{`C:\bin\npm.CMD`, []string{`"&calc.exe`}, false},
		{`C:\bin\x.bat`, []string{"%PATH%"}, false},
		{`C:\bin\x.bat. .`, []string{"a|b"}, false},
		{`C:\bin\x.bat`, []string{"a\nb"}, false},
		{`C:\a&b\x.bat`, nil, false},
	}
	for _, tc := range cases {
		if got := safeForBatch(tc.path, tc.args); got != tc.want {
			t.Errorf("%s %q: %v", tc.path, tc.args, got)
		}
	}
}
