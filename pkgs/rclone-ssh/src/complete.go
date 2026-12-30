package main

import (
	"bufio"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
)

type completer struct {
	out        io.Writer
	run        func(name string, args ...string) (string, error)
	readConfig func() (string, error)
	forward    func(args []string) int
}

func defaultCommandRunner(name string, args ...string) (string, error) {
	out, err := exec.Command(name, args...).Output()
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func defaultSSHConfigReader() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	data, err := os.ReadFile(filepath.Join(home, ".ssh", "config"))
	if err != nil {
		return "", err
	}
	return string(data), nil
}

// handleComplete is the entry point for the __complete subcommand.
func handleComplete(args []string) int {
	c := completer{
		out:        os.Stdout,
		run:        defaultCommandRunner,
		readConfig: defaultSSHConfigReader,
		forward:    forwardToRclone,
	}
	return c.handle(args)
}

// handle routes the completion request to the appropriate handler.
func (c completer) handle(args []string) int {
	var last string
	if len(args) > 0 {
		last = args[len(args)-1]
	}

	switch {
	case isHostPath(last):
		host, _, _ := strings.Cut(last, ":")
		if rcloneOut, err := c.run("rclone", "listremotes"); err == nil {
			for line := range strings.SplitSeq(strings.TrimSpace(rcloneOut), "\n") {
				if strings.TrimSuffix(strings.TrimSpace(line), ":") == host {
					return c.forward(args)
				}
			}
		}
		// Branch A: Remote file listing via SSH
		c.completeRemoteFiles(last)
		return 0
	case len(args) >= 2 && !strings.HasPrefix(last, "-"):
		// Branch B: List SSH hosts and rclone remotes
		c.completeHosts()
		return 0
	default:
		// Branch C: Forward to rclone for subcommands and flags
		return c.forward(args)
	}
}

// shQuote wraps a string in single quotes, escaping existing single quotes,
// so it can be safely passed to a POSIX shell.
func shQuote(s string) string {
	if s == "" {
		return ""
	}
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}

// completeRemoteFiles queries a remote host via SSH for directory contents.
// Uses raw ssh with ControlMaster for near-zero latency.
func (c completer) completeRemoteFiles(word string) {
	host, pathPrefix, _ := strings.Cut(word, ":")
	glob := shQuote(pathPrefix) + "*"

	out, err := c.run("ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "--", host, "command", "ls", "-d1pL", "--", glob)
	if err != nil {
		fmt.Fprintln(c.out, ":1") // Emit error directive
		return
	}

	for entry := range strings.SplitSeq(strings.TrimSpace(out), "\n") {
		if entry != "" {
			fmt.Fprintf(c.out, "%s:%s\n", host, entry)
		}
	}

	fmt.Fprintln(c.out, ":2") // Emit noSpace directive
}

// completeHosts prints available SSH hosts and configured rclone remotes.
func (c completer) completeHosts() {
	if raw, err := c.readConfig(); err == nil {
		for _, h := range parseSSHConfigHosts(raw) {
			fmt.Fprintf(c.out, "%s:\n", h)
		}
	}

	if rcloneOut, err := c.run("rclone", "listremotes"); err == nil {
		for remote := range strings.SplitSeq(strings.TrimSpace(rcloneOut), "\n") {
			if remote != "" {
				fmt.Fprintln(c.out, remote)
			}
		}
	}

	fmt.Fprintln(c.out, ":2") // Emit noSpace directive
}

// forwardToRclone proxies the completion request to the system's rclone binary.
func forwardToRclone(args []string) int {
	cmd := exec.Command("rclone", append([]string{"__complete"}, args...)...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return 1
	}
	return cmd.ProcessState.ExitCode()
}

// parseSSHConfigHosts extracts concrete hostnames from SSH config contents.
// Skips wildcards (*) and negations (!), matching zsh's native behavior.
func parseSSHConfigHosts(raw string) []string {
	seen := map[string]bool{}
	scanner := bufio.NewScanner(strings.NewReader(raw))

	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}

		idx := strings.IndexAny(line, " \t=")
		if idx < 0 {
			continue
		}
		key := line[:idx]
		if !strings.EqualFold(key, "Host") {
			continue
		}

		value := strings.TrimLeft(line[idx:], " \t=")
		for _, pattern := range strings.Fields(value) {
			if strings.ContainsAny(pattern, "*?") || strings.HasPrefix(pattern, "!") {
				continue
			}
			seen[pattern] = true
		}
	}

	return slices.Sorted(maps.Keys(seen))
}

// isHostPath checks if the word conforms to "host:path" or "host:" syntax.
func isHostPath(word string) bool {
	if strings.HasPrefix(word, "-") {
		return false
	}
	host, _, ok := strings.Cut(word, ":")
	return ok && host != ""
}
