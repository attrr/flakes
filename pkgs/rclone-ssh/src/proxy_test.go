package main

import (
	"reflect"
	"testing"
)

func TestParseProxyCommand(t *testing.T) {
	tests := []struct {
		cmd  string
		want *ProxyInfo
	}{
		{"connect-proxy -S proxy.example.com:1080 %h %p", &ProxyInfo{Type: "socks5", Address: "proxy.example.com:1080"}},
		{"connect-proxy -H http-proxy.example.com:8080 %h %p", &ProxyInfo{Type: "http", Address: "http-proxy.example.com:8080"}},
		{"nc -X 5 -x socks.lan:1080 %h %p", &ProxyInfo{Type: "socks5", Address: "socks.lan:1080"}},
		{"nc -X connect -x http.proxy:3128 %h %p", &ProxyInfo{Type: "http", Address: "http.proxy:3128"}},
		{"/usr/bin/nc -X 5 -x proxy:1080 %h %p", &ProxyInfo{Type: "socks5", Address: "proxy:1080"}},
		{"ncat -X 5 -x proxy:1080 %h %p", &ProxyInfo{Type: "socks5", Address: "proxy:1080"}},
		{"nc -X 5 %h %p", nil},
		{"ssh -W %h:%p jumphost", nil},
		{"/bin/bash -c 'connect %h %p'", nil},
		{"socat - TCP:%h:%p", nil},
		{"", nil},
	}

	for _, tt := range tests {
		got := ParseProxyCommand(tt.cmd)
		if !reflect.DeepEqual(got, tt.want) {
			t.Errorf("ParseProxyCommand(%q) = %+v, want %+v", tt.cmd, got, tt.want)
		}
	}
}

func TestProxyInfo_RcloneProxyFlag(t *testing.T) {
	tests := []struct {
		info     ProxyInfo
		wantName string
		wantVal  string
	}{
		{ProxyInfo{Type: "socks5", Address: "proxy:1080"}, "socks_proxy", "proxy:1080"},
		{ProxyInfo{Type: "http", Address: "proxy:8080"}, "http_proxy", "http://proxy:8080"},
	}

	for _, tt := range tests {
		name, val := tt.info.RcloneProxyFlag()
		if name != tt.wantName || val != tt.wantVal {
			t.Errorf("(%+v).RcloneProxyFlag() = (%q, %q), want (%q, %q)", tt.info, name, val, tt.wantName, tt.wantVal)
		}
	}
}
