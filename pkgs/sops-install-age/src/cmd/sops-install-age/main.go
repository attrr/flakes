package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"

	"sops-install-age/internal/install"
	"sops-install-age/internal/keys"
)

func main() {
	noChown := flag.Bool("no-chown", false, "skip chown (for unprivileged tests)")
	flag.Parse()

	if flag.NArg() != 1 {
		fmt.Fprintf(os.Stderr, "usage: sops-install-age [--no-chown] <manifest.json>\n")
		os.Exit(1)
	}

	raw, err := os.ReadFile(flag.Arg(0))
	if err != nil {
		fmt.Fprintf(os.Stderr, "sops-install-age: read manifest: %v\n", err)
		os.Exit(1)
	}

	var m install.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		fmt.Fprintf(os.Stderr, "sops-install-age: parse manifest: %v\n", err)
		os.Exit(1)
	}

	if len(m.Secrets) == 0 {
		return
	}

	ids, err := keys.Load(m.SSHKeyPaths, m.AgeKeyFile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "sops-install-age: %v\n", err)
		os.Exit(1)
	}

	res, err := install.Apply(m, ids, !*noChown && os.Geteuid() == 0)
	if err != nil {
		fmt.Fprintf(os.Stderr, "sops-install-age: %v\n", err)
		os.Exit(1)
	}

	install.NotifyFinit(m.InitctlPath, res)
}
