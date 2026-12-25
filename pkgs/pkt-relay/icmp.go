package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"log"
	"net"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	icmpHeaderLen      = 8
	icmpv4EchoRequest  = 8
	icmpv4EchoReply    = 0
	icmpv6EchoRequest  = 128
	icmpv6EchoReply    = 129
	sessionIdleExpiry  = 120 * time.Second
	flowIdleExpiry     = 60 * time.Second
	maxSessions        = 32
	maxFlowsPerSession = 256
	localSockBufBytes  = 2 * 1024 * 1024
	wanSockBufBytes    = 16 * 1024 * 1024
)

func icmpChecksum(b []byte) uint16 {
	var sum uint32
	for i := 0; i+1 < len(b); i += 2 {
		sum += uint32(binary.BigEndian.Uint16(b[i : i+2]))
	}
	if len(b)%2 == 1 {
		sum += uint32(b[len(b)-1]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return ^uint16(sum)
}

// buildICMPEchoInto writes an ICMPv4 or ICMPv6 Echo packet into dst (cap >= 8+len(payload)).
// On Linux, IPPROTO_ICMPV6 sockets automatically compute the IPv6 pseudo-header checksum at offset 2.
func buildICMPEchoInto(dst []byte, icmpType byte, echoID, seq uint16, payload []byte, isV6 bool) []byte {
	pkt := dst[:icmpHeaderLen+len(payload)]
	pkt[0] = icmpType
	pkt[1] = 0
	pkt[2] = 0
	pkt[3] = 0
	binary.BigEndian.PutUint16(pkt[4:6], echoID)
	binary.BigEndian.PutUint16(pkt[6:8], seq)
	copy(pkt[icmpHeaderLen:], payload)
	if !isV6 {
		binary.BigEndian.PutUint16(pkt[2:4], icmpChecksum(pkt))
	}
	return pkt
}

func buildICMPEcho(icmpType byte, echoID, seq uint16, payload []byte, isV6 bool) []byte {
	return buildICMPEchoInto(make([]byte, icmpHeaderLen+len(payload)), icmpType, echoID, seq, payload, isV6)
}

func stripICMP(buf []byte, isV6 bool) ([]byte, bool) {
	if len(buf) < icmpHeaderLen {
		return nil, false
	}
	if isV6 {
		// Linux ip6:ipv6-icmp raw sockets omit the IPv6 header.
		return buf, true
	}
	off := 0
	if len(buf) >= 20+icmpHeaderLen && (buf[0]>>4) == 4 && buf[9] == 1 {
		ihl := int(buf[0]&0x0f) * 4
		if ihl >= 20 && len(buf) >= ihl+icmpHeaderLen {
			off = ihl
		}
	}
	return buf[off:], true
}

func normalizePeerIP(ip net.IP, isV6 bool) net.IP {
	if ip == nil {
		return nil
	}
	if !isV6 {
		return ip.To4()
	}
	if ip.To4() != nil {
		return nil
	}
	return ip.To16()
}

func isPrivateOrTailscaleIP(ip net.IP) bool {
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() {
		return true
	}
	if ip4 := ip.To4(); ip4 != nil {
		// 100.64.0.0/10 (CGNAT / Tailscale)
		return ip4[0] == 100 && (ip4[1]&0xc0) == 64
	}
	return false
}

func isTransientReadErr(err error) bool {
	return errors.Is(err, syscall.EINTR) || errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.ENOBUFS)
}

type upstreamFlow struct {
	conn       *net.UDPConn
	lastActive atomic.Int64 // unix nanos
}

type clientFlow struct {
	addr       *net.UDPAddr
	lastActive int64 // unix nanos
}

type icmpServerConfig struct {
	Listen          string
	Upstream        string
	PSK             []byte
	MaxMbps         float64
	PingPassthrough bool
}

type icmpServerSession struct {
	id         uint32
	ciph       *sessionCipher
	mu         sync.Mutex
	peerIP     net.IP
	echoID     uint16
	lastActive time.Time
	replay     replayWindow
	upAddr     *net.UDPAddr
	flows      map[uint16]*upstreamFlow
	stopped    atomic.Bool
}

func (s *icmpServerSession) close() {
	if s.stopped.CompareAndSwap(false, true) {
		s.mu.Lock()
		for fid, f := range s.flows {
			_ = f.conn.Close()
			delete(s.flows, fid)
		}
		s.mu.Unlock()
	}
}

func (s *icmpServerSession) gcFlows(now time.Time) {
	cutoff := now.Add(-flowIdleExpiry).UnixNano()
	s.mu.Lock()
	for fid, f := range s.flows {
		if f.lastActive.Load() < cutoff {
			_ = f.conn.Close()
			delete(s.flows, fid)
		}
	}
	s.mu.Unlock()
}

func (s *icmpServerSession) evictOldestFlowLocked() {
	var oldestID uint16
	var oldestTS int64
	first := true
	for fid, f := range s.flows {
		ts := f.lastActive.Load()
		if first || ts < oldestTS {
			oldestTS = ts
			oldestID = fid
			first = false
		}
	}
	if !first {
		_ = s.flows[oldestID].conn.Close()
		delete(s.flows, oldestID)
	}
}

func (s *icmpServerSession) getOrDialFlow(flowID uint16, now time.Time, onResp func(flowID uint16, data []byte)) *upstreamFlow {
	s.mu.Lock()
	if s.stopped.Load() {
		s.mu.Unlock()
		return nil
	}
	if f, ok := s.flows[flowID]; ok {
		f.lastActive.Store(now.UnixNano())
		s.mu.Unlock()
		return f
	}
	if len(s.flows) >= maxFlowsPerSession {
		s.evictOldestFlowLocked()
	}
	uc, err := net.DialUDP("udp", nil, s.upAddr)
	if err != nil {
		s.mu.Unlock()
		return nil
	}
	_ = uc.SetReadBuffer(localSockBufBytes)
	_ = uc.SetWriteBuffer(localSockBufBytes)
	f := &upstreamFlow{conn: uc}
	f.lastActive.Store(now.UnixNano())
	s.flows[flowID] = f
	s.mu.Unlock()

	go func(fid uint16, fl *upstreamFlow) {
		defer func() {
			s.mu.Lock()
			if s.flows[fid] == fl {
				delete(s.flows, fid)
			}
			s.mu.Unlock()
			_ = fl.conn.Close()
		}()
		rbuf := make([]byte, 2048)
		for {
			rn, rerr := fl.conn.Read(rbuf)
			if rerr != nil {
				if s.stopped.Load() || errors.Is(rerr, net.ErrClosed) {
					return
				}
				if errors.Is(rerr, syscall.ECONNREFUSED) {
					// Transient upstream restart (e.g. sing-box reload): back off briefly instead of leaking/zombifying.
					time.Sleep(25 * time.Millisecond)
					continue
				}
				return
			}
			if rn == 0 || rn > maxInnerDatagram {
				continue
			}
			fl.lastActive.Store(time.Now().UnixNano())
			onResp(fid, rbuf[:rn])
		}
	}(flowID, f)
	return f
}

func runICMPServer(cfg icmpServerConfig) error {
	hk, err := newHandshakeKeys(cfg.PSK)
	if err != nil {
		return err
	}

	bindStr := cfg.Listen
	if bindStr == "" {
		bindStr = "0.0.0.0"
	}
	bindIP := net.ParseIP(bindStr)
	if bindIP == nil {
		return fmt.Errorf("invalid icmp -listen IP: %q", bindStr)
	}
	isV6 := bindIP.To4() == nil

	netProto := "ip4:icmp"
	var reqType, repType byte = icmpv4EchoRequest, icmpv4EchoReply
	if isV6 {
		netProto = "ip6:ipv6-icmp"
		reqType, repType = icmpv6EchoRequest, icmpv6EchoReply
	}

	ic, err := net.ListenIP(netProto, &net.IPAddr{IP: bindIP})
	if err != nil {
		return err
	}
	defer ic.Close()
	_ = ic.SetReadBuffer(wanSockBufBytes)
	_ = ic.SetWriteBuffer(wanSockBufBytes)

	upAddr, err := net.ResolveUDPAddr("udp", cfg.Upstream)
	if err != nil {
		return err
	}

	txRL := newRateLimiter(cfg.MaxMbps, 512*1024)
	hsRL := newIPRateLimiter(10, 20)
	nonceCache := newNonceReplayCache()
	var pingExtRL, pingPrivRL *ipRateLimiter
	if cfg.PingPassthrough {
		pingExtRL = newIPRateLimiter(5, 10)
		pingPrivRL = newIPRateLimiter(50, 100)
	}

	var txSeq atomic.Uint32
	var mu sync.Mutex
	sessions := make(map[uint32]*icmpServerSession)

	sendHandshakeReply := func(ip net.IP, echoID uint16, plain []byte) {
		sp := getWireBuf()
		wp := getWireBuf()
		sealed := sealHandshake(hk.hsS2C, (*sp)[:0], plain)
		seq := uint16(txSeq.Add(1))
		pkt := buildICMPEchoInto(*wp, repType, echoID, seq, sealed, isV6)
		_, _ = ic.WriteTo(pkt, &net.IPAddr{IP: ip})
		putWireBuf(sp)
		putWireBuf(wp)
	}

	sendSessionReply := func(s *icmpServerSession, ip net.IP, echoID uint16, plain []byte) {
		sp := getWireBuf()
		wp := getWireBuf()
		estLen := icmpHeaderLen + nonceSize + len(plain) + gcmTagSize
		if txRL != nil {
			txRL.wait(estLen)
		}
		// Assign counter AFTER pacing so concurrent writers stay in-order for replayWindow.
		sealed := sealSession(s.ciph.s2c, (*sp)[:0], s.id, s.ciph.cgen.next(), plain)
		seq := uint16(txSeq.Add(1))
		pkt := buildICMPEchoInto(*wp, repType, echoID, seq, sealed, isV6)
		_, _ = ic.WriteTo(pkt, &net.IPAddr{IP: ip})
		putWireBuf(sp)
		putWireBuf(wp)
	}

	gcStop := make(chan struct{})
	defer func() {
		close(gcStop)
		var toClose []*icmpServerSession
		mu.Lock()
		for id, s := range sessions {
			delete(sessions, id)
			toClose = append(toClose, s)
		}
		mu.Unlock()
		for _, s := range toClose {
			s.close()
		}
	}()

	go func() {
		tk := time.NewTicker(15 * time.Second)
		defer tk.Stop()
		for {
			select {
			case <-gcStop:
				return
			case <-tk.C:
				now := time.Now()
				var expired []*icmpServerSession
				mu.Lock()
				for id, s := range sessions {
					s.mu.Lock()
					idle := now.Sub(s.lastActive) > sessionIdleExpiry
					s.mu.Unlock()
					if idle {
						delete(sessions, id)
						expired = append(expired, s)
					} else {
						s.gcFlows(now)
					}
				}
				mu.Unlock()
				for _, s := range expired {
					s.close()
				}
			}
		}
	}()

	log.Printf("pkt-relay %s server (%s) -> %s (max=%.0fMbps ping_passthrough=%v)",
		netProto, bindIP, cfg.Upstream, cfg.MaxMbps, cfg.PingPassthrough)

	buf := make([]byte, 2048)
	plainBuf := make([]byte, 2048)
	ctrlWire := make([]byte, 256)
	kaReply := []byte{pktKeepalive}

	for {
		n, addr, err := ic.ReadFrom(buf)
		if err != nil {
			if isTransientReadErr(err) {
				continue
			}
			return err
		}
		ipAddr, ok := addr.(*net.IPAddr)
		if !ok {
			continue
		}
		srcIP := normalizePeerIP(ipAddr.IP, isV6)
		if srcIP == nil {
			continue
		}
		icmpPkt, ok := stripICMP(buf[:n], isV6)
		if !ok || icmpPkt[0] != reqType || icmpPkt[1] != 0 {
			continue
		}
		echoID := binary.BigEndian.Uint16(icmpPkt[4:6])
		echoSeq := binary.BigEndian.Uint16(icmpPkt[6:8])
		payload := icmpPkt[icmpHeaderLen:]

		tryPingPassthrough := func() {
			if !cfg.PingPassthrough || len(payload) > 64 {
				return
			}
			rl := pingExtRL
			if isPrivateOrTailscaleIP(srcIP) {
				rl = pingPrivRL
			}
			if rl.allow(srcIP) {
				reply := buildICMPEchoInto(ctrlWire, repType, echoID, echoSeq, payload, isV6)
				_, _ = ic.WriteTo(reply, &net.IPAddr{IP: srcIP})
			}
		}

		if len(payload) < 4 {
			tryPingPassthrough()
			continue
		}

		now := time.Now()
		prefix := binary.BigEndian.Uint32(payload[0:4])
		if prefix == 0 {
			// Handshake packet (per-IP rate limited, <= 1.0x reply).
			if !hsRL.allow(srcIP) {
				continue
			}
			plain, err := openHandshake(hk.hsC2S, plainBuf, payload)
			if err != nil {
				tryPingPassthrough()
				continue
			}
			hasCookie, clientNonce, serverNonce, cookie, err := parseHandshakeInit(plain, now)
			if err != nil {
				continue
			}
			if !hasCookie {
				sNonce := randomBytes(serverNonceLen)
				c := hk.makeCookie(srcIP, clientNonce, sNonce, now.Unix()/15)
				sendHandshakeReply(srcIP, echoID, buildHandshakeChallenge(clientNonce, sNonce, c))
				continue
			}
			if !hk.verifyCookie(srcIP, clientNonce, serverNonce, cookie, now) {
				continue
			}
			// Key anti-replay on server-minted serverNonce: replays of verified Init+cookie are
			// rejected (0x), while a client retrying after a lost HandshakeAccept gets a fresh serverNonce.
			if !nonceCache.checkAndAdd(serverNonce, now) {
				continue
			}

			var evicted *icmpServerSession
			mu.Lock()
			if len(sessions) >= maxSessions {
				var oldestID uint32
				var oldestTime time.Time
				first := true
				for id, s := range sessions {
					s.mu.Lock()
					la := s.lastActive
					s.mu.Unlock()
					if first || la.Before(oldestTime) {
						oldestTime = la
						oldestID = id
						first = false
					}
				}
				if !first {
					evicted = sessions[oldestID]
					delete(sessions, oldestID)
				}
			}
			var sid uint32
			for {
				sid = randomUint32()
				if _, exists := sessions[sid]; !exists {
					break
				}
			}
			ciph, cerr := hk.deriveSessionCipher(sid, clientNonce, serverNonce)
			if cerr != nil {
				mu.Unlock()
				if evicted != nil {
					evicted.close()
				}
				continue
			}
			s := &icmpServerSession{
				id:         sid,
				ciph:       ciph,
				peerIP:     append(net.IP(nil), srcIP...),
				echoID:     echoID,
				lastActive: now,
				upAddr:     upAddr,
				flows:      make(map[uint16]*upstreamFlow),
			}
			sessions[sid] = s
			mu.Unlock()
			if evicted != nil {
				evicted.close()
			}

			// Strictly 1x HandshakeAccept (0.65x wire size).
			sendHandshakeReply(srcIP, echoID, buildHandshakeAccept(sid, clientNonce, serverNonce))
			continue
		}

		// Session data/keepalive packet: unknown sessID is silently dropped (0x amplification).
		mu.Lock()
		s := sessions[prefix]
		mu.Unlock()
		if s == nil {
			tryPingPassthrough()
			continue
		}

		// Check source IP BEFORE mutating replayWindow to prevent spoofed-IP replay poisoning.
		s.mu.Lock()
		sameIP := s.peerIP.Equal(srcIP)
		s.mu.Unlock()
		if !sameIP {
			continue
		}

		_, counter, plain, err := openSession(s.ciph.c2s, plainBuf, payload)
		if err != nil || len(plain) < 1 {
			continue
		}
		if !s.replay.checkAndMark(counter) {
			continue
		}

		s.mu.Lock()
		s.echoID = echoID
		s.lastActive = now
		s.mu.Unlock()

		switch plain[0] {
		case pktKeepalive:
			sendSessionReply(s, srcIP, echoID, kaReply)
		case pktRawData:
			if len(plain) <= 1+flowHeaderLen {
				continue
			}
			flowID := binary.BigEndian.Uint16(plain[1:3])
			f := s.getOrDialFlow(flowID, now, func(fid uint16, data []byte) {
				s.mu.Lock()
				pip := s.peerIP
				eid := s.echoID
				s.mu.Unlock()
				pp := getWireBuf()
				pbuf := (*pp)[:1+flowHeaderLen+len(data)]
				pbuf[0] = pktRawData
				binary.BigEndian.PutUint16(pbuf[1:3], fid)
				copy(pbuf[3:], data)
				sendSessionReply(s, pip, eid, pbuf)
				putWireBuf(pp)
			})
			if f != nil {
				_, _ = f.conn.Write(plain[3:])
			}
		}
	}
}

type clientTimings struct {
	Tick              time.Duration
	KeepaliveInterval time.Duration
	KeepaliveRetry    time.Duration
	DeadLinkTimeout   time.Duration
	HardRxTimeout     time.Duration
}

func defaultClientTimings() clientTimings {
	return clientTimings{
		Tick:              400 * time.Millisecond,
		KeepaliveInterval: 10 * time.Second,
		KeepaliveRetry:    2 * time.Second,
		DeadLinkTimeout:   12 * time.Second,
		HardRxTimeout:     30 * time.Second,
	}
}

type icmpClientConfig struct {
	Listen      string
	Server      string
	PSK         []byte
	MaxMbps     float64
	IdleTimeout time.Duration
}

type pendingLocalPkt struct {
	flowID uint16
	data   []byte
}

func runICMPClient(cfg icmpClientConfig) error {
	hk, err := newHandshakeKeys(cfg.PSK)
	if err != nil {
		return err
	}
	uaddr, err := net.ResolveUDPAddr("udp", cfg.Listen)
	if err != nil {
		return err
	}
	uc, err := net.ListenUDP("udp", uaddr)
	if err != nil {
		return err
	}
	defer uc.Close()
	_ = uc.SetReadBuffer(wanSockBufBytes)
	_ = uc.SetWriteBuffer(wanSockBufBytes)

	ipAddr, err := net.ResolveIPAddr("ip", cfg.Server)
	if err != nil {
		return err
	}
	isV6 := ipAddr.IP.To4() == nil
	netProto := "ip4:icmp"
	var reqType, repType byte = icmpv4EchoRequest, icmpv4EchoReply
	if isV6 {
		netProto = "ip6:ipv6-icmp"
		reqType, repType = icmpv6EchoRequest, icmpv6EchoReply
	}

	txRL := newRateLimiter(cfg.MaxMbps, 512*1024)
	var txSeq atomic.Uint32

	timings := defaultClientTimings()
	var stateMu sync.Mutex
	var ic *net.IPConn
	flows := make(map[uint16]*clientFlow)
	var pending []pendingLocalPkt
	var sessID uint32
	var sessCiph *sessionCipher
	var rxReplay replayWindow
	nextEchoID := func() uint16 {
		id := uint16(randomUint32() & 0xffff)
		if id == 0 {
			id = 0x5052
		}
		return id
	}
	echoID := nextEchoID()
	// On-demand by default (IdleTimeout > 0): keep no WAN socket and send 0 packets until local traffic arrives.
	active := cfg.IdleTimeout <= 0
	established := false
	clientNonce := randomBytes(clientNonceLen)
	lastHS := time.Time{}
	lastLocal := time.Time{}
	lastRx := time.Now()
	lastKA := time.Time{}
	unackedSince := time.Time{}

	doneCh := make(chan struct{})
	defer func() {
		close(doneCh)
		stateMu.Lock()
		oldIC := ic
		ic = nil
		stateMu.Unlock()
		if oldIC != nil {
			_ = oldIC.Close()
		}
	}()

	sendHandshake := func(conn *net.IPConn, eid uint16, plain []byte) {
		if conn == nil {
			return
		}
		sp := getWireBuf()
		wp := getWireBuf()
		sealed := sealHandshake(hk.hsC2S, (*sp)[:0], plain)
		seq := uint16(txSeq.Add(1))
		pkt := buildICMPEchoInto(*wp, reqType, eid, seq, sealed, isV6)
		_, _ = conn.Write(pkt)
		putWireBuf(sp)
		putWireBuf(wp)
	}

	sendSession := func(conn *net.IPConn, sid uint32, ciph *sessionCipher, eid uint16, plain []byte) {
		if conn == nil {
			return
		}
		estLen := icmpHeaderLen + nonceSize + len(plain) + gcmTagSize
		if txRL != nil {
			txRL.wait(estLen)
		}
		sp := getWireBuf()
		wp := getWireBuf()
		sealed := sealSession(ciph.c2s, (*sp)[:0], sid, ciph.cgen.next(), plain)
		seq := uint16(txSeq.Add(1))
		pkt := buildICMPEchoInto(*wp, reqType, eid, seq, sealed, isV6)
		_, _ = conn.Write(pkt)
		putWireBuf(sp)
		putWireBuf(wp)
	}

	startReader := func(conn *net.IPConn) {
		go func() {
			defer func() {
				stateMu.Lock()
				if ic == conn {
					ic = nil
					established = false
					sessID = 0
					sessCiph = nil
					unackedSince = time.Time{}
					clientNonce = randomBytes(clientNonceLen)
				}
				stateMu.Unlock()
				_ = conn.Close()
			}()
			buf := make([]byte, 2048)
			plainBuf := make([]byte, 2048)
			for {
				n, err := conn.Read(buf)
				if err != nil {
					if isTransientReadErr(err) || errors.Is(err, syscall.ECONNREFUSED) {
						continue
					}
					return
				}
				icmpPkt, ok := stripICMP(buf[:n], isV6)
				if !ok || icmpPkt[0] != repType || icmpPkt[1] != 0 {
					continue
				}
				payload := icmpPkt[icmpHeaderLen:]
				if len(payload) < 4 {
					continue
				}

				now := time.Now()
				prefix := binary.BigEndian.Uint32(payload[0:4])
				if prefix == 0 {
					plain, err := openHandshake(hk.hsS2C, plainBuf, payload)
					if err != nil || len(plain) < 1 {
						continue
					}
					switch plain[0] {
					case pktHandshakeChallenge:
						if len(plain) != handshakeChallengeLen {
							continue
						}
						cNonce := plain[1:17]
						sNonce := plain[17:33]
						cookie := plain[33:65]
						stateMu.Lock()
						match := ic == conn && active && !established && bytes.Equal(cNonce, clientNonce)
						eid := echoID
						if match {
							lastRx = now
						}
						stateMu.Unlock()
						if !match {
							continue
						}
						sendHandshake(conn, eid, buildHandshakeInit(cNonce, sNonce, cookie, now))

					case pktHandshakeAccept:
						if len(plain) != handshakeAcceptLen {
							continue
						}
						newSID := binary.BigEndian.Uint32(plain[1:5])
						cNonce := plain[5:21]
						sNonce := plain[21:37]
						if newSID == 0 {
							continue
						}
						stateMu.Lock()
						if ic != conn || !active || established || !bytes.Equal(cNonce, clientNonce) {
							stateMu.Unlock()
							continue
						}
						ciph, cerr := hk.deriveSessionCipher(newSID, cNonce, sNonce)
						if cerr != nil {
							stateMu.Unlock()
							continue
						}
						sessID = newSID
						sessCiph = ciph
						rxReplay.reset()
						established = true
						lastRx = now
						lastKA = now
						unackedSince = time.Time{}
						eid := echoID
						flushed := pending
						pending = nil
						stateMu.Unlock()
						log.Printf("pkt-relay %s session %x established with %s", netProto, newSID, cfg.Server)
						for _, pp := range flushed {
							wb := getWireBuf()
							pbuf := (*wb)[:3+len(pp.data)]
							pbuf[0] = pktRawData
							binary.BigEndian.PutUint16(pbuf[1:3], pp.flowID)
							copy(pbuf[3:], pp.data)
							sendSession(conn, newSID, ciph, eid, pbuf)
							putWireBuf(wb)
						}
					}
					continue
				}

				stateMu.Lock()
				if ic != conn {
					stateMu.Unlock()
					return
				}
				curSID := sessID
				curCiph := sessCiph
				stateMu.Unlock()
				if curCiph == nil || prefix != curSID {
					continue
				}
				_, counter, plain, err := openSession(curCiph.s2c, plainBuf, payload)
				if err != nil || len(plain) < 1 {
					continue
				}
				if !rxReplay.checkAndMark(counter) {
					continue
				}
				switch plain[0] {
				case pktKeepalive:
					stateMu.Lock()
					if ic == conn {
						lastRx = now
						unackedSince = time.Time{}
					}
					stateMu.Unlock()
				case pktRawData:
					if len(plain) <= 1+flowHeaderLen {
						continue
					}
					flowID := binary.BigEndian.Uint16(plain[1:3])
					stateMu.Lock()
					if ic != conn {
						stateMu.Unlock()
						return
					}
					cf := flows[flowID]
					var lp *net.UDPAddr
					if cf != nil {
						lp = cf.addr
						cf.lastActive = now.UnixNano()
					}
					lastRx = now
					unackedSince = time.Time{}
					lastLocal = now
					stateMu.Unlock()
					if lp != nil {
						_, _ = uc.WriteToUDP(plain[3:], lp)
					}
				}
			}
		}()
	}

	var dialMu sync.Mutex
	ensureConn := func() *net.IPConn {
		stateMu.Lock()
		c := ic
		act := active
		stateMu.Unlock()
		if c != nil || !act {
			return c
		}
		dialMu.Lock()
		defer dialMu.Unlock()
		stateMu.Lock()
		if ic != nil || !active {
			c = ic
			stateMu.Unlock()
			return c
		}
		stateMu.Unlock()

		conn, derr := net.DialIP(netProto, nil, ipAddr)
		if derr != nil {
			return nil
		}
		_ = conn.SetReadBuffer(wanSockBufBytes)
		_ = conn.SetWriteBuffer(wanSockBufBytes)

		stateMu.Lock()
		if !active || ic != nil {
			c = ic
			stateMu.Unlock()
			_ = conn.Close()
			return c
		}
		ic = conn
		stateMu.Unlock()
		startReader(conn)
		return conn
	}

	maybeStartHandshake := func(force bool) {
		conn := ensureConn()
		if conn == nil {
			return
		}
		now := time.Now()
		stateMu.Lock()
		if !active || established || ic != conn || (!force && now.Sub(lastHS) < 350*time.Millisecond) {
			stateMu.Unlock()
			return
		}
		lastHS = now
		eid := echoID
		n := append([]byte(nil), clientNonce...)
		stateMu.Unlock()
		sendHandshake(conn, eid, buildHandshakeInit(n, nil, nil, now))
	}

	// On-demand handshake retry + keepalive + idle sleep + flow GC loop
	go func() {
		if cfg.IdleTimeout <= 0 {
			maybeStartHandshake(true)
		}
		tk := time.NewTicker(timings.Tick)
		defer tk.Stop()
		kaPkt := []byte{pktKeepalive}
		gcTick := 0
		for {
			select {
			case <-doneCh:
				return
			case <-tk.C:
				now := time.Now()
				stateMu.Lock()
				if cfg.IdleTimeout > 0 && active && !lastLocal.IsZero() && now.Sub(lastLocal) > cfg.IdleTimeout {
					oldIC := ic
					ic = nil
					active = false
					established = false
					sessID = 0
					sessCiph = nil
					unackedSince = time.Time{}
					pending = nil
					clear(flows)
					stateMu.Unlock()
					if oldIC != nil {
						_ = oldIC.Close()
					}
					log.Printf("pkt-relay %s client idle (%s), sleeping", netProto, cfg.IdleTimeout)
					continue
				}
				act := active
				est := established
				conn := ic
				sid := sessID
				ciph := sessCiph
				eid := echoID
				dead := act && est && ((!unackedSince.IsZero() && now.Sub(unackedSince) >= timings.DeadLinkTimeout) || now.Sub(lastRx) >= timings.HardRxTimeout)
				if dead {
					established = false
					sessID = 0
					sessCiph = nil
					unackedSince = time.Time{}
					clientNonce = randomBytes(clientNonceLen)
					est = false
				}
				sendKA := false
				if act && est && conn != nil && ciph != nil {
					needKA := now.Sub(lastRx) >= timings.KeepaliveInterval || (!unackedSince.IsZero() && now.Sub(unackedSince) >= timings.KeepaliveRetry)
					if needKA && now.Sub(lastKA) >= timings.KeepaliveRetry {
						lastKA = now
						if unackedSince.IsZero() {
							unackedSince = now
						}
						sendKA = true
					}
				}
				gcTick++
				if gcTick >= 35 {
					gcTick = 0
					cutoff := now.Add(-flowIdleExpiry).UnixNano()
					for fid, cf := range flows {
						if cf.lastActive < cutoff {
							delete(flows, fid)
						}
					}
				}
				stateMu.Unlock()

				if !act {
					continue
				}
				if !est || conn == nil {
					maybeStartHandshake(false)
				} else if sendKA {
					sendSession(conn, sid, ciph, eid, kaPkt)
				}
			}
		}
	}()

	log.Printf("pkt-relay %s client %s -> %s (idle=%s)", netProto, cfg.Listen, cfg.Server, cfg.IdleTimeout)

	buf := make([]byte, 2048)
	plainBuf := make([]byte, 2048)
	for {
		n, peer, err := uc.ReadFromUDP(buf)
		if err != nil {
			return err
		}
		if n == 0 || n > maxInnerDatagram {
			continue
		}
		now := time.Now()
		flowID := uint16(peer.Port)
		stateMu.Lock()
		cf := flows[flowID]
		if cf == nil {
			flows[flowID] = &clientFlow{addr: peer, lastActive: now.UnixNano()}
		} else {
			cf.addr = peer
			cf.lastActive = now.UnixNano()
		}
		waking := !active
		if waking {
			active = true
			established = false
			sessID = 0
			sessCiph = nil
			echoID = nextEchoID()
			clientNonce = randomBytes(clientNonceLen)
			lastHS = time.Time{}
			lastRx = now
			lastKA = time.Time{}
			unackedSince = time.Time{}
		}
		lastLocal = now
		est := established
		conn := ic
		sid := sessID
		ciph := sessCiph
		eid := echoID
		if !est || ciph == nil || conn == nil {
			if len(pending) < 16 {
				cp := make([]byte, n)
				copy(cp, buf[:n])
				pending = append(pending, pendingLocalPkt{flowID: flowID, data: cp})
			}
		} else if unackedSince.IsZero() {
			unackedSince = now
		}
		stateMu.Unlock()

		if !est || ciph == nil || conn == nil {
			maybeStartHandshake(waking)
			continue
		}
		plainBuf[0] = pktRawData
		binary.BigEndian.PutUint16(plainBuf[1:3], flowID)
		copy(plainBuf[3:3+n], buf[:n])
		sendSession(conn, sid, ciph, eid, plainBuf[:3+n])
	}
}
