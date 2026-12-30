package main

import (
	"bufio"
	"fmt"
	"os/exec"
	"strings"
)

// ResolvedHost holds SSH connection parameters extracted from ssh -G.
type ResolvedHost struct {
	Host          string // HostName (resolved IP or FQDN)
	User          string
	Port          string
	IdentityFiles []string // all IdentityFile entries, in order
	ProxyCommand  string   // empty if none or "none"
	IdentityAgent string   // empty if unset, "none" or "SSH_AUTH_SOCK"
}

// ResolveSSH invokes ssh -G to resolve the effective configuration for
// a given hostname. All parsing — Include directives, Match blocks,
// wildcards — is delegated to the ssh binary.
func ResolveSSH(hostname string) (*ResolvedHost, error) {
	out, err := exec.Command("ssh", "-G", hostname).Output()
	if err != nil {
		return nil, fmt.Errorf("ssh -G %s: %w", hostname, err)
	}
	return parseSSHGOutput(string(out))
}

// parseSSHGOutput parses the "key value" lines emitted by ssh -G.
func parseSSHGOutput(raw string) (*ResolvedHost, error) {
	r := &ResolvedHost{}
	scanner := bufio.NewScanner(strings.NewReader(raw))

	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		key, val, ok := strings.Cut(line, " ")
		if !ok {
			continue
		}

		switch strings.ToLower(key) {
		case "hostname":
			r.Host = val
		case "user":
			r.User = val
		case "port":
			r.Port = val
		case "identityfile":
			r.IdentityFiles = append(r.IdentityFiles, val)
		case "proxycommand":
			if val != "none" {
				r.ProxyCommand = val
			}
		case "identityagent":
			if val != "none" && val != "SSH_AUTH_SOCK" {
				r.IdentityAgent = val
			}
		}
	}

	if err := scanner.Err(); err != nil {
		return nil, fmt.Errorf("parsing ssh -G output: %w", err)
	}
	if r.Host == "" {
		return nil, fmt.Errorf("ssh -G returned no hostname")
	}
	return r, nil
}
