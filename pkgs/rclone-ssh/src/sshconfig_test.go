package main

import (
	"reflect"
	"strings"
	"testing"
)

func TestParseSSHGOutput(t *testing.T) {
	tests := []struct {
		name string
		raw  string
		want *ResolvedHost
	}{
		{
			name: "full",
			raw: `hostname 192.168.1.100
user deploy
port 2222
identityfile ~/.ssh/id_ed25519
identityfile ~/.ssh/id_rsa
proxycommand connect-proxy -S proxy.example.com:1080 %h %p
identityagent /run/user/1000/ssh-tpm-agent.sock
`,
			want: &ResolvedHost{
				Host:          "192.168.1.100",
				User:          "deploy",
				Port:          "2222",
				IdentityFiles: []string{"~/.ssh/id_ed25519", "~/.ssh/id_rsa"},
				ProxyCommand:  "connect-proxy -S proxy.example.com:1080 %h %p",
				IdentityAgent: "/run/user/1000/ssh-tpm-agent.sock",
			},
		},
		{
			name: "minimal with none and extra fields",
			raw: `hostname server.example.com
user admin
port 22
forwardagent no
loglevel INFO
proxycommand none
identityagent none
`,
			want: &ResolvedHost{
				Host: "server.example.com",
				User: "admin",
				Port: "22",
			},
		},
		{
			name: "case insensitive and SSH_AUTH_SOCK sentinel",
			raw: `HostName myhost.example.com
User admin
Port 443
IdentityFile /home/test/.ssh/key
IdentityAgent SSH_AUTH_SOCK
`,
			want: &ResolvedHost{
				Host:          "myhost.example.com",
				User:          "admin",
				Port:          "443",
				IdentityFiles: []string{"/home/test/.ssh/key"},
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := parseSSHGOutput(tt.raw)
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if !reflect.DeepEqual(got, tt.want) {
				t.Errorf("got %+v, want %+v", got, tt.want)
			}
		})
	}
}

func TestParseSSHGOutput_Errors(t *testing.T) {
	for _, raw := range []string{"", "user root\nport 22\n"} {
		_, err := parseSSHGOutput(raw)
		if err == nil {
			t.Fatalf("parseSSHGOutput(%q): expected error, got nil", raw)
		}
		if !strings.Contains(err.Error(), "no hostname") {
			t.Errorf("parseSSHGOutput(%q): error = %v, want 'no hostname'", raw, err)
		}
	}
}
