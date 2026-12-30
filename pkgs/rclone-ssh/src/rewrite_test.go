package main

import (
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func mockResolver(hosts map[string]*ResolvedHost) sshResolver {
	return func(hostname string) (*ResolvedHost, error) {
		if r, ok := hosts[hostname]; ok {
			return r, nil
		}
		return nil, fmt.Errorf("unknown host: %s", hostname)
	}
}

func mockRemotes(names ...string) remoteListFunc {
	return func() (map[string]bool, error) {
		m := map[string]bool{}
		for _, n := range names {
			m[n] = true
		}
		return m, nil
	}
}

const sftpDefaults = "key_use_agent=true,shell_type=unix,md5sum_command=md5sum,sha1sum_command=sha1sum"

func TestRewriteArgs(t *testing.T) {
	resolve := mockResolver(map[string]*ResolvedHost{
		"serverA": {Host: "10.0.0.1", User: "deploy", Port: "2222"},
		"serverB": {Host: "10.0.0.2", User: "admin", Port: "22"},
		"proxied": {
			Host:         "192.168.1.1",
			User:         "root",
			Port:         "22",
			ProxyCommand: "connect-proxy -S socks.example.com:1080 %h %p",
		},
	})
	remotes := mockRemotes("gdrive:", "s3:")

	tests := []struct {
		name string
		args []string
		want []string
	}{
		{
			name: "single remote with custom port",
			args: []string{"ls", "serverA:/data"},
			want: []string{"ls", ":sftp,host=10.0.0.1,user=deploy,port=2222," + sftpDefaults + ":/data"},
		},
		{
			name: "dual remote with flags and default port omitted",
			args: []string{"--verbose", "copy", "serverA:/src", "serverB:/dst", "--progress"},
			want: []string{
				"--verbose",
				"copy",
				":sftp,host=10.0.0.1,user=deploy,port=2222," + sftpDefaults + ":/src",
				":sftp,host=10.0.0.2,user=admin," + sftpDefaults + ":/dst",
				"--progress",
			},
		},
		{
			name: "remote and local path",
			args: []string{"sync", "serverB:/remote", "/local/dst", "--dry-run"},
			want: []string{"sync", ":sftp,host=10.0.0.2,user=admin," + sftpDefaults + ":/remote", "/local/dst", "--dry-run"},
		},
		{
			name: "empty path after colon",
			args: []string{"ls", "serverB:"},
			want: []string{"ls", ":sftp,host=10.0.0.2,user=admin," + sftpDefaults + ":"},
		},
		{
			name: "with SOCKS5 proxy",
			args: []string{"ls", "proxied:/"},
			want: []string{"ls", `:sftp,host=192.168.1.1,user=root,` + sftpDefaults + `,socks_proxy="socks.example.com:1080":/`},
		},
		{
			name: "configured remote passthrough",
			args: []string{"ls", "gdrive:/photos"},
			want: []string{"ls", "gdrive:/photos"},
		},
		{
			name: "on-the-fly backend passthrough",
			args: []string{"ls", ":sftp,host=example.com:/data"},
			want: []string{"ls", ":sftp,host=example.com:/data"},
		},
		{
			name: "windows drive and URL scheme passthrough",
			args: []string{"copy", `C:\Users\test`, "https://example.com/file"},
			want: []string{"copy", `C:\Users\test`, "https://example.com/file"},
		},
		{
			name: "unknown host falls back to passthrough",
			args: []string{"ls", "badhost:/path"},
			want: []string{"ls", "badhost:/path"},
		},
		{
			name: "plain command and empty args",
			args: []string{"version"},
			want: []string{"version"},
		},
		{
			name: "no args",
			args: []string{},
			want: []string{},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, _ := rewriteArgsWith(tt.args, resolve, remotes)
			if !reflect.DeepEqual(got, tt.want) {
				t.Errorf("got  %v\nwant %v", got, tt.want)
			}
		})
	}
}

func TestRewriteArgs_IdentityAgent(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", "/run/user/1000")
	resolve := mockResolver(map[string]*ResolvedHost{
		"tpm":   {Host: "10.0.0.1", IdentityAgent: "$XDG_RUNTIME_DIR/ssh-tpm-agent.sock"},
		"plain": {Host: "10.0.0.2"},
		"other": {Host: "10.0.0.3", IdentityAgent: "/tmp/other.sock"},
	})
	remotes := mockRemotes()

	_, agent := rewriteArgsWith([]string{"copy", "plain:/a", "tpm:/b"}, resolve, remotes)
	if agent != "/run/user/1000/ssh-tpm-agent.sock" {
		t.Errorf("agent = %q, want expanded socket path", agent)
	}

	_, agent = rewriteArgsWith([]string{"copy", "plain:/a", "/local"}, resolve, remotes)
	if agent != "" {
		t.Errorf("agent = %q, want empty", agent)
	}

	// Conflicting agents: the first wins.
	_, agent = rewriteArgsWith([]string{"copy", "tpm:/a", "other:/b"}, resolve, remotes)
	if agent != "/run/user/1000/ssh-tpm-agent.sock" {
		t.Errorf("agent = %q, want first host's agent", agent)
	}
}

func TestBuildSFTPBackend(t *testing.T) {
	keyPath := filepath.Join(t.TempDir(), "id key")
	if err := os.WriteFile(keyPath, nil, 0600); err != nil {
		t.Fatal(err)
	}

	t.Run("picks first existing key file and quotes spaces", func(t *testing.T) {
		r := &ResolvedHost{
			Host:          "10.0.0.1",
			User:          "deploy",
			IdentityFiles: []string{"/nonexistent/key", keyPath},
		}
		got := buildSFTPBackend(r, "/data", "myhost")
		wantSubstr := `key_file="` + keyPath + `"`
		if !strings.Contains(got, wantSubstr) {
			t.Errorf("got %q, want %q", got, wantSubstr)
		}
	})

	t.Run("skips nonexistent key files", func(t *testing.T) {
		r := &ResolvedHost{
			Host:          "10.0.0.1",
			IdentityFiles: []string{"/nonexistent/key"},
		}
		if got := buildSFTPBackend(r, "/", "host"); strings.Contains(got, "key_file=") {
			t.Errorf("nonexistent key should be skipped, got %q", got)
		}
	})

	t.Run("HTTP proxy quoted", func(t *testing.T) {
		r := &ResolvedHost{
			Host:         "10.0.0.1",
			ProxyCommand: "connect-proxy -H http-proxy.lan:8080 %h %p",
		}
		got := buildSFTPBackend(r, "/", "host")
		if !strings.Contains(got, `http_proxy="http://http-proxy.lan:8080"`) {
			t.Errorf("HTTP proxy not in output: %q", got)
		}
	})
}
