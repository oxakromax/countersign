package main

import (
	"os"

	"github.com/oxakromax/vistobueno/cli/internal/cli"
	"github.com/oxakromax/vistobueno/cli/internal/hardening"
)

func main() {
	hardening.Harden()
	os.Exit(cli.Main(os.Args[1:]))
}
