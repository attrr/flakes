package main

import (
	"bytes"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

func TestIsHostPath(t *testing.T) {
	tests := []struct {
		word string
		want bool
	}{
		{"myhost:/path", true},
		{"myhost:", true},
		{"host:relative", true},
		{"C:", true},
		{"--flag", false},
		{"-v", false},
		{":sftp,host=x:", false},
		{"copy", false},
		{"", false},
		{"/local/path", false},
	}
	for _, tt := range tests {
		if got := isHostPath(tt.word); got != tt.want {
			t.Errorf("isHostPath(%q) = %v, want %v", tt.word, got, tt.want)
		}
	}
}

func TestParseSSHConfigHosts(t *testing.T) {
	tests := []struct {
		name   string
		config string
		want   []string
	}{
		{
			name: "filters wildcards and negations, deduplicates and sorts",
			config: `# A comment
Host server1 server2
    HostName 10.0.0.1
Host *.example.com !negated ?single
    User wildcard
Host server3
Host server1
    Port 2222
Host jump-host bastion
`,
			want: []string{"bastion", "jump-host", "server1", "server2", "server3"},
		},
		{
			name:   "equals syntax",
			config: "Host=equalhost\nHost = spacedhost\n",
			want:   []string{"equalhost", "spacedhost"},
		},
		{
			name:   "tab separated",
			config: "Host\ttabhost\n\tHostName 10.0.0.1\n",
			want:   []string{"tabhost"},
		},
		{
			name:   "only wildcards",
			config: "Host *\nHost *.internal\n",
			want:   nil,
		},
		{
			name:   "empty",
			config: "",
			want:   nil,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := parseSSHConfigHosts(tt.config); !reflect.DeepEqual(got, tt.want) {
				t.Errorf("got %v, want %v", got, tt.want)
			}
		})
	}
}

func TestCompleteRemoteFiles(t *testing.T) {
	tests := []struct {
		name     string
		word     string
		sshOut   string
		sshErr   error
		wantHost string
		wantGlob string
		wantOut  string
	}{
		{
			name:     "path prefix",
			word:     "myhost:/usr/lo",
			sshOut:   "/usr/local/\n/usr/local/bin/\n",
			wantHost: "myhost",
			wantGlob: "'/usr/lo'*",
			wantOut:  "myhost:/usr/local/\nmyhost:/usr/local/bin/\n:2\n",
		},
		{
			name:     "empty path",
			word:     "myhost:",
			sshOut:   "bin/\netc/\n",
			wantHost: "myhost",
			wantGlob: "*",
			wantOut:  "myhost:bin/\nmyhost:etc/\n:2\n",
		},
		{
			name:     "shell quotes spaces and single quotes",
			word:     "myhost:/my dir/it's",
			sshOut:   "/my dir/it's ok\n",
			wantHost: "myhost",
			wantGlob: "'/my dir/it'\\''s'*",
			wantOut:  "myhost:/my dir/it's ok\n:2\n",
		},
		{
			name:     "ssh error emits error directive",
			word:     "badhost:/path",
			sshErr:   fmt.Errorf("connection refused"),
			wantHost: "badhost",
			wantGlob: "'/path'*",
			wantOut:  ":1\n",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var buf bytes.Buffer
			c := completer{
				out: &buf,
				run: func(name string, args ...string) (string, error) {
					if name != "ssh" {
						t.Fatalf("command = %q, want ssh", name)
					}
					if got := args[len(args)-1]; got != tt.wantGlob {
						t.Errorf("glob = %q, want %q", got, tt.wantGlob)
					}
					if !strings.Contains(strings.Join(args, " "), "-- "+tt.wantHost+" command ls") {
						t.Errorf("unexpected ssh args: %v", args)
					}
					return tt.sshOut, tt.sshErr
				},
			}

			c.completeRemoteFiles(tt.word)
			if buf.String() != tt.wantOut {
				t.Errorf("output = %q, want %q", buf.String(), tt.wantOut)
			}
		})
	}
}

func TestCompleteHosts(t *testing.T) {
	tests := []struct {
		name      string
		sshConfig string
		sshErr    error
		rcloneOut string
		rcloneErr error
		wantOut   string
	}{
		{
			name:      "ssh hosts and rclone remotes",
			sshConfig: "Host server1\nHost server2\nHost *.wildcard\n",
			rcloneOut: "gdrive:\ns3:\n",
			wantOut:   "server1:\nserver2:\ngdrive:\ns3:\n:2\n",
		},
		{
			name:      "rclone unavailable",
			sshConfig: "Host myhost\n",
			rcloneErr: fmt.Errorf("rclone not found"),
			wantOut:   "myhost:\n:2\n",
		},
		{
			name:      "ssh config unavailable",
			sshErr:    fmt.Errorf("no config"),
			rcloneOut: "gdrive:\n",
			wantOut:   "gdrive:\n:2\n",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var buf bytes.Buffer
			c := completer{
				out: &buf,
				run: func(name string, args ...string) (string, error) {
					return tt.rcloneOut, tt.rcloneErr
				},
				readConfig: func() (string, error) {
					return tt.sshConfig, tt.sshErr
				},
			}

			c.completeHosts()
			if buf.String() != tt.wantOut {
				t.Errorf("output = %q, want %q", buf.String(), tt.wantOut)
			}
		})
	}
}

func TestHandleComplete(t *testing.T) {
	tests := []struct {
		name        string
		args        []string
		wantForward bool
		wantContain string
	}{
		{
			name:        "Branch A: SSH host path completes remote files",
			args:        []string{"copy", "myhost:/data/"},
			wantContain: "myhost:file1\n",
		},
		{
			name:        "Branch A: configured rclone remote forwards to rclone",
			args:        []string{"copy", "gdrive:/photos/"},
			wantForward: true,
		},
		{
			name:        "Branch B: remote position lists SSH hosts and rclone remotes",
			args:        []string{"copy", ""},
			wantContain: "testhost:\ngdrive:\n",
		},
		{
			name:        "Branch C: subcommand position forwards to rclone",
			args:        []string{""},
			wantForward: true,
		},
		{
			name:        "Branch C: flag position forwards to rclone",
			args:        []string{"copy", "--"},
			wantForward: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var buf bytes.Buffer
			forwarded := false
			c := completer{
				out: &buf,
				run: func(name string, args ...string) (string, error) {
					switch name {
					case "ssh":
						return "file1\nfile2\n", nil
					case "rclone":
						return "gdrive:\n", nil
					default:
						return "", fmt.Errorf("unexpected command: %s", name)
					}
				},
				readConfig: func() (string, error) {
					return "Host testhost\n", nil
				},
				forward: func(args []string) int {
					forwarded = true
					return 0
				},
			}

			if ret := c.handle(tt.args); ret != 0 {
				t.Errorf("exit code = %d, want 0", ret)
			}
			if forwarded != tt.wantForward {
				t.Errorf("forwarded = %v, want %v", forwarded, tt.wantForward)
			}
			if tt.wantContain != "" && !strings.Contains(buf.String(), tt.wantContain) {
				t.Errorf("output = %q, want substring %q", buf.String(), tt.wantContain)
			}
		})
	}
}
