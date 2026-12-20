package main

import (
	"os"

	"github.com/oxakromax/countersign/cli/internal/cli"
	"github.com/oxakromax/countersign/cli/internal/hardening"
)

func main() {
	hardening.Harden()
	os.Exit(cli.Main(os.Args[1:]))
}
