package main

import (
	"bytes"
	"flag"
	"fmt"
	"log"
	"os"
	"time"
)

func loadPSK(pskFile string) ([]byte, error) {
	if pskFile != "" {
		raw, err := os.ReadFile(pskFile)
		if err != nil {
			return nil, err
		}
		psk := bytes.TrimSpace(raw)
		if len(psk) < 16 {
			return nil, fmt.Errorf("psk in %s is too short (%d bytes, need >= 16)", pskFile, len(psk))
		}
		return psk, nil
	}
	if env := bytes.TrimSpace([]byte(os.Getenv("PKT_RELAY_PSK"))); len(env) >= 16 {
		return env, nil
	}
	return nil, fmt.Errorf("must provide -psk-file (or PKT_RELAY_PSK env >= 16 bytes)")
}

func main() {
	role := flag.String("role", "", "server|client")
	mode := flag.String("mode", "", "icmp|udp-fec")
	listen := flag.String("listen", "", "local listen address (IP for icmp server, host:port for udp-fec server or any client)")
	server := flag.String("server", "", "remote server address (IP for icmp client, host:port for udp-fec client)")
	upstream := flag.String("upstream", "", "local UDP upstream target (server role)")
	pskFile := flag.String("psk-file", "", "path to file containing pre-shared key (>= 16 bytes)")
	maxMbps := flag.Float64("max-mbps", 250, "max outer TX rate in Mbps (0 disables)")
	idleSec := flag.Int("idle-sec", 90, "client: seconds of local inactivity before sleeping with zero traffic (0 = always keepalive)")
	pingPassthrough := flag.Bool("ping-passthrough", true, "icmp server: rate-limited 1x echo reply for unauthenticated <=64B pings")

	fecK := flag.Int("fec-k", 32, "udp-fec source group size (1..64)")
	fecR := flag.Int("fec-r", 88, "udp-fec repair packets per full group (ceiling when -fec-adaptive is enabled)")
	fecMinR := flag.Int("fec-min-r", 7, "udp-fec minimum repair packets for small flushed groups")
	fecAdaptive := flag.Bool("fec-adaptive", true, "udp-fec dynamically adapt repair count to peer loss feedback")
	fecAdaptiveMinR := flag.Int("fec-adaptive-min-r", 4, "udp-fec minimum full-group repair packets when -fec-adaptive is enabled")
	fecFlushMs := flag.Int("fec-flush-ms", 4, "udp-fec early group flush timeout in ms")
	fecReorderMs := flag.Int("fec-reorder-ms", 15, "udp-fec receiver in-order reassembly timeout in ms (0 disables)")
	flag.Parse()

	psk, err := loadPSK(*pskFile)
	if err != nil {
		log.Fatal(err)
	}

	fecCfg := fecConfig{
		K:            *fecK,
		R:            *fecR,
		MinR:         *fecMinR,
		Adaptive:     *fecAdaptive,
		AdaptiveMinR: *fecAdaptiveMinR,
		Flush:        time.Duration(*fecFlushMs) * time.Millisecond,
		Reorder:      time.Duration(*fecReorderMs) * time.Millisecond,
		MaxMbps:      *maxMbps,
	}

	switch *role + ":" + *mode {
	case "server:icmp":
		if *upstream == "" {
			log.Fatal("-upstream is required for server:icmp")
		}
		err = runICMPServer(icmpServerConfig{
			Listen:          *listen,
			Upstream:        *upstream,
			PSK:             psk,
			MaxMbps:         *maxMbps,
			PingPassthrough: *pingPassthrough,
		})
	case "client:icmp":
		if *listen == "" || *server == "" {
			log.Fatal("-listen and -server are required for client:icmp")
		}
		err = runICMPClient(icmpClientConfig{
			Listen:      *listen,
			Server:      *server,
			PSK:         psk,
			MaxMbps:     *maxMbps,
			IdleTimeout: time.Duration(*idleSec) * time.Second,
		})
	case "server:udp-fec":
		if *listen == "" || *upstream == "" {
			log.Fatal("-listen and -upstream are required for server:udp-fec")
		}
		err = runUDPFECServer(udpFECServerConfig{
			Listen:   *listen,
			Upstream: *upstream,
			PSK:      psk,
			FEC:      fecCfg,
		})
	case "client:udp-fec":
		if *listen == "" || *server == "" {
			log.Fatal("-listen and -server are required for client:udp-fec")
		}
		err = runUDPFECClient(udpFECClientConfig{
			Listen:      *listen,
			Server:      *server,
			PSK:         psk,
			FEC:         fecCfg,
			IdleTimeout: time.Duration(*idleSec) * time.Second,
		})
	default:
		log.Fatalf("invalid -role=%q -mode=%q (use role=server|client, mode=icmp|udp-fec)", *role, *mode)
	}

	if err != nil {
		log.Fatal(err)
	}
}
