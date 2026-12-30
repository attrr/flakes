package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
)

// sshResolver resolves an SSH hostname to connection parameters.
// Production uses ResolveSSH; tests inject mocks.
type sshResolver func(hostname string) (*ResolvedHost, error)

// remoteListFunc returns the set of already-configured rclone remotes.
type remoteListFunc func() (map[string]bool, error)

// RewriteArgs scans args for host:path references, resolves each via
// SSH config, and rewrites them to rclone's on-the-fly :sftp backend.
// It also returns the IdentityAgent socket of the rewritten hosts, if
// any, since rclone only talks to $SSH_AUTH_SOCK.
func RewriteArgs(args []string) ([]string, string) {
	return rewriteArgsWith(args, ResolveSSH, listRcloneRemotes)
}

// rewriteArgsWith is the testable core with injectable dependencies.
func rewriteArgsWith(args []string, resolve sshResolver, listRemotes remoteListFunc) ([]string, string) {
	remotes, err := listRemotes()
	if err != nil {
		remotes = map[string]bool{}
		fmt.Fprintf(os.Stderr, "rclone-ssh: warning: could not list rclone remotes: %v\n", err)
	}

	out := make([]string, 0, len(args))
	agent := ""

	for _, arg := range args {
		// Pass flags through unchanged. We deliberately do not try to
		// consume flag values: rclone flags use --key=value form, and
		// bare values after flags won't match the host:path pattern.
		if strings.HasPrefix(arg, "-") {
			out = append(out, arg)
			continue
		}

		// No colon, or already an on-the-fly backend (e.g. :sftp,host=...:path).
		name, path, ok := strings.Cut(arg, ":")
		if !ok || name == "" {
			out = append(out, arg)
			continue
		}

		// Single-letter prefix (Windows drive), local paths containing '/', or URL schemes (scheme://...).
		if len(name) == 1 || strings.ContainsAny(name, "/\\") || strings.HasPrefix(path, "//") {
			out = append(out, arg)
			continue
		}

		// Known rclone remote — pass through to rclone as-is.
		if remotes[name+":"] || remotes[name] {
			out = append(out, arg)
			continue
		}

		// Resolve via SSH config; fall back to pass-through on failure.
		resolved, err := resolve(name)
		if err != nil {
			fmt.Fprintf(os.Stderr, "rclone-ssh: warning: could not resolve SSH host %q: %v (passing through)\n", name, err)
			out = append(out, arg)
			continue
		}

		out = append(out, buildSFTPBackend(resolved, path, name))

		if a := expandAgent(resolved.IdentityAgent); a != "" {
			switch {
			case agent == "":
				agent = a
			case agent != a:
				fmt.Fprintf(os.Stderr, "rclone-ssh: warning: host %q wants agent %s, but only one agent can be used; using %s\n", name, a, agent)
			}
		}
	}

	return out, agent
}

func expandHome(p string) string {
	if strings.HasPrefix(p, "~/") {
		if home, err := os.UserHomeDir(); err == nil {
			return home + p[1:]
		}
	}
	return p
}

// expandAgent expands ~ and environment variables in an IdentityAgent
// value, as ssh does.
func expandAgent(a string) string {
	return os.ExpandEnv(expandHome(a))
}

// buildSFTPBackend produces a :sftp,key=val,...:path connection string
// from resolved SSH config. Values containing special characters are
// quoted to avoid ambiguity with rclone's connection-string separators.
func buildSFTPBackend(r *ResolvedHost, path, originalHost string) string {
	var params []string
	addParam := func(k, v string) {
		params = append(params, k+"="+quoteValue(v))
	}

	addParam("host", r.Host)
	if r.User != "" {
		addParam("user", r.User)
	}
	if r.Port != "" && r.Port != "22" {
		addParam("port", r.Port)
	}

	// Use the first identity file that exists on disk. ssh -G may
	// list defaults (e.g. ~/.ssh/id_rsa) even when they are absent.
	for _, kf := range r.IdentityFiles {
		kf = expandHome(kf)
		if _, err := os.Stat(kf); err == nil {
			addParam("key_file", kf)
			break
		}
	}

	// Supply defaults so rclone skips auto-detection (which emits
	// "Can't save config" notices on ephemeral on-the-fly backends).
	params = append(params,
		"key_use_agent=true",
		"shell_type=unix",
		"md5sum_command=md5sum",
		"sha1sum_command=sha1sum",
	)

	if r.ProxyCommand != "" {
		if proxy := ParseProxyCommand(r.ProxyCommand); proxy != nil {
			name, value := proxy.RcloneProxyFlag()
			addParam(name, value)
		} else {
			fmt.Fprintf(os.Stderr, "rclone-ssh: warning: unsupported ProxyCommand for host %q: %s\n", originalHost, r.ProxyCommand)
		}
	}

	return fmt.Sprintf(":sftp,%s:%s", strings.Join(params, ","), path)
}

// quoteValue wraps v in double quotes when it contains characters that
// conflict with rclone's connection-string grammar (, : " ' = or space).
// Rclone escapes double quotes inside quoted values by doubling them ("").
func quoteValue(v string) string {
	if strings.ContainsAny(v, ",:\"'= ") {
		return "\"" + strings.ReplaceAll(v, "\"", "\"\"") + "\""
	}
	return v
}

// listRcloneRemotes queries rclone for configured remotes (e.g. "gdrive:").
func listRcloneRemotes() (map[string]bool, error) {
	out, err := exec.Command("rclone", "listremotes").Output()
	if err != nil {
		return nil, err
	}
	remotes := map[string]bool{}
	for line := range strings.SplitSeq(strings.TrimSpace(string(out)), "\n") {
		if line = strings.TrimSpace(line); line != "" {
			remotes[line] = true
		}
	}
	return remotes, nil
}
