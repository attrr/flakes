package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"log"
	"net"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type udpFECServerConfig struct {
	Listen   string
	Upstream string
	PSK      []byte
	FEC      fecConfig
}

type udpFECServerSession struct {
	id         uint32
	ciph       *sessionCipher
	mu         sync.Mutex
	peerAddr   *net.UDPAddr
	lastActive time.Time
	replay     replayWindow
	upAddr     *net.UDPAddr
	flows      map[uint16]*upstreamFlow
	fecTx      *fecSender
	fecRx      *fecReceiver
	stopped    atomic.Bool
}

func (s *udpFECServerSession) close() {
	if s.stopped.CompareAndSwap(false, true) {
		s.fecTx.close()
		s.fecRx.close()
		s.mu.Lock()
		for fid, f := range s.flows {
			_ = f.conn.Close()
			delete(s.flows, fid)
		}
		s.mu.Unlock()
	}
}

func (s *udpFECServerSession) gcFlows(now time.Time) {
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

func (s *udpFECServerSession) evictOldestFlowLocked() {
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

func (s *udpFECServerSession) getOrDialFlow(flowID uint16, now time.Time) *upstreamFlow {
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
		pbuf := make([]byte, 2048)
		for {
			rn, rerr := fl.conn.Read(rbuf)
			if rerr != nil {
				if s.stopped.Load() || errors.Is(rerr, net.ErrClosed) {
					return
				}
				if errors.Is(rerr, syscall.ECONNREFUSED) {
					time.Sleep(25 * time.Millisecond)
					continue
				}
				return
			}
			if rn == 0 || rn > maxInnerDatagram {
				continue
			}
			fl.lastActive.Store(time.Now().UnixNano())
			binary.BigEndian.PutUint16(pbuf[0:2], fid)
			copy(pbuf[2:2+rn], rbuf[:rn])
			s.fecTx.push(pbuf[:2+rn])
		}
	}(flowID, f)
	return f
}

func runUDPFECServer(cfg udpFECServerConfig) error {
	hk, err := newHandshakeKeys(cfg.PSK)
	if err != nil {
		return err
	}
	laddr, err := net.ResolveUDPAddr("udp", cfg.Listen)
	if err != nil {
		return err
	}
	pc, err := net.ListenUDP("udp", laddr)
	if err != nil {
		return err
	}
	defer pc.Close()
	_ = pc.SetReadBuffer(wanSockBufBytes)
	_ = pc.SetWriteBuffer(wanSockBufBytes)

	upAddr, err := net.ResolveUDPAddr("udp", cfg.Upstream)
	if err != nil {
		return err
	}

	return serveUDPFEC(pc, upAddr, hk, cfg.FEC, nil)
}

func serveUDPFEC(pc *net.UDPConn, upAddr *net.UDPAddr, hk *handshakeKeys, fecCfg fecConfig, stopCh <-chan struct{}) error {
	txRL := newRateLimiter(fecCfg.MaxMbps, 512*1024)
	hsRL := newIPRateLimiter(10, 20)
	nonceCache := newNonceReplayCache()

	var mu sync.Mutex
	sessions := make(map[uint32]*udpFECServerSession)

	sendHandshake := func(dst *net.UDPAddr, plain []byte) {
		sp := getWireBuf()
		sealed := sealHandshake(hk.hsS2C, (*sp)[:0], plain)
		_, _ = pc.WriteToUDP(sealed, dst)
		putWireBuf(sp)
	}

	sendSession := func(s *udpFECServerSession, dst *net.UDPAddr, plain []byte, isRepair bool) {
		estLen := nonceSize + len(plain) + gcmTagSize
		if txRL != nil {
			if isRepair {
				// Pace repairs (sleeping only when deficit >= 250us); assign counter AFTER pacing.
				txRL.wait(estLen)
			} else {
				// Systematic packets emit at 0ms delay while still debiting max-mbps budget.
				txRL.debit(estLen)
			}
		}
		sp := getWireBuf()
		sealed := sealSession(s.ciph.s2c, (*sp)[:0], s.id, s.ciph.cgen.next(), plain)
		_, _ = pc.WriteToUDP(sealed, dst)
		putWireBuf(sp)
	}

	gcStop := make(chan struct{})
	defer func() {
		close(gcStop)
		var toClose []*udpFECServerSession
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
			case <-stopCh:
				_ = pc.Close()
				return
			case <-tk.C:
				now := time.Now()
				var expired []*udpFECServerSession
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

	log.Printf("pkt-relay udp-fec server %s -> %s (k=%d r=%d min-r=%d flush=%s reorder=%s max=%.0fMbps)",
		pc.LocalAddr(), upAddr, fecCfg.K, fecCfg.R, fecCfg.MinR, fecCfg.Flush, fecCfg.Reorder, fecCfg.MaxMbps)

	buf := make([]byte, 2048)
	plainBuf := make([]byte, 2048)
	kaReply := []byte{pktKeepalive}

	for {
		n, peer, err := pc.ReadFromUDP(buf)
		if err != nil {
			if isTransientReadErr(err) {
				continue
			}
			return err
		}
		if n < 4 {
			continue
		}

		now := time.Now()
		prefix := binary.BigEndian.Uint32(buf[0:4])
		if prefix == 0 {
			if !hsRL.allow(peer.IP) {
				continue
			}
			plain, err := openHandshake(hk.hsC2S, plainBuf, buf[:n])
			if err != nil {
				continue
			}
			hasCookie, clientNonce, serverNonce, cookie, err := parseHandshakeInit(plain, now)
			if err != nil {
				continue
			}
			if !hasCookie {
				sNonce := randomBytes(serverNonceLen)
				c := hk.makeCookie(peer.IP, clientNonce, sNonce, now.Unix()/15)
				sendHandshake(peer, buildHandshakeChallenge(clientNonce, sNonce, c))
				continue
			}
			if !hk.verifyCookie(peer.IP, clientNonce, serverNonce, cookie, now) {
				continue
			}
			// Key anti-replay on server-minted serverNonce so lost HandshakeAccept recovers on next retry.
			if !nonceCache.checkAndAdd(serverNonce, now) {
				continue
			}

			var evicted *udpFECServerSession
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
			s := &udpFECServerSession{
				id:         sid,
				ciph:       ciph,
				peerAddr:   peer,
				lastActive: now,
				upAddr:     upAddr,
				flows:      make(map[uint16]*upstreamFlow),
			}
			sess := s
			sess.fecRx = newFECReceiver(fecCfg.Reorder, func(payload []byte) {
				if len(payload) <= flowHeaderLen {
					return
				}
				fid := binary.BigEndian.Uint16(payload[0:2])
				if f := sess.getOrDialFlow(fid, time.Now()); f != nil {
					_, _ = f.conn.Write(payload[2:])
				}
			})
			sess.fecTx = newFECSender(fecCfg, uint64(sid)^uint64(now.UnixNano()), func(p []byte, isRepair bool) {
				sess.mu.Lock()
				pa := sess.peerAddr
				sess.mu.Unlock()
				sendSession(sess, pa, p, isRepair)
			})
			sessions[sid] = s
			mu.Unlock()
			if evicted != nil {
				evicted.close()
			}

			// Strictly 1x HandshakeAccept (0.65x wire size).
			sendHandshake(peer, buildHandshakeAccept(sid, clientNonce, serverNonce))
			continue
		}

		// Session packet: unknown sessID is silently dropped (0x amplification).
		mu.Lock()
		s := sessions[prefix]
		mu.Unlock()
		if s == nil {
			continue
		}

		// Check source IP BEFORE mutating replayWindow to prevent spoofed-IP replay poisoning.
		s.mu.Lock()
		sameIP := s.peerAddr.IP.Equal(peer.IP)
		s.mu.Unlock()
		if !sameIP {
			continue
		}

		_, counter, plain, err := openSession(s.ciph.c2s, plainBuf, buf[:n])
		if err != nil || len(plain) < 1 {
			continue
		}
		if !s.replay.checkAndMark(counter) {
			continue
		}

		s.mu.Lock()
		s.peerAddr = peer
		s.lastActive = now
		s.mu.Unlock()

		switch plain[0] {
		case pktKeepalive:
			sendSession(s, peer, kaReply, false)
		case pktFECSystematic, pktFECRepair:
			s.fecRx.onPacket(plain)
		}
	}
}

type udpFECClientConfig struct {
	Listen      string
	Server      string
	PSK         []byte
	FEC         fecConfig
	IdleTimeout time.Duration
}

func runUDPFECClient(cfg udpFECClientConfig) error {
	hk, err := newHandshakeKeys(cfg.PSK)
	if err != nil {
		return err
	}
	laddr, err := net.ResolveUDPAddr("udp", cfg.Listen)
	if err != nil {
		return err
	}
	uc, err := net.ListenUDP("udp", laddr)
	if err != nil {
		return err
	}
	defer uc.Close()
	_ = uc.SetReadBuffer(wanSockBufBytes)
	_ = uc.SetWriteBuffer(wanSockBufBytes)

	raddr, err := net.ResolveUDPAddr("udp", cfg.Server)
	if err != nil {
		return err
	}

	return dialUDPFECWithOptions(uc, raddr, hk, cfg.FEC, cfg.IdleTimeout, defaultClientTimings(), nil, nil)
}

func dialUDPFEC(uc *net.UDPConn, raddr *net.UDPAddr, hk *handshakeKeys, fecCfg fecConfig, idleTimeout time.Duration, stopCh <-chan struct{}) error {
	return dialUDPFECWithOptions(uc, raddr, hk, fecCfg, idleTimeout, defaultClientTimings(), nil, stopCh)
}

func dialUDPFECWithOptions(uc *net.UDPConn, raddr *net.UDPAddr, hk *handshakeKeys, fecCfg fecConfig, idleTimeout time.Duration, timings clientTimings, dialFn func() (*net.UDPConn, error), stopCh <-chan struct{}) error {
	if dialFn == nil {
		dialFn = func() (*net.UDPConn, error) {
			return net.DialUDP("udp", nil, raddr)
		}
	}
	txRL := newRateLimiter(fecCfg.MaxMbps, 512*1024)

	var stateMu sync.Mutex
	var rc *net.UDPConn
	flows := make(map[uint16]*clientFlow)
	var pending []pendingLocalPkt
	var sessID uint32
	var sessCiph *sessionCipher
	var rxReplay replayWindow
	var fecTx *fecSender
	var fecRx *fecReceiver
	// On-demand by default (idleTimeout > 0): keep no WAN socket and send 0 packets until local traffic arrives.
	active := idleTimeout <= 0
	established := false
	clientNonce := randomBytes(clientNonceLen)
	lastHS := time.Time{}
	lastLocal := time.Time{}
	lastRx := time.Now()
	lastKA := time.Time{}
	unackedSince := time.Time{}

	closeFECAsync := func(tx *fecSender, rx *fecReceiver) {
		if tx != nil || rx != nil {
			go func() {
				if tx != nil {
					tx.close()
				}
				if rx != nil {
					rx.close()
				}
			}()
		}
	}

	sendHandshake := func(conn *net.UDPConn, plain []byte) {
		if conn == nil {
			return
		}
		sp := getWireBuf()
		sealed := sealHandshake(hk.hsC2S, (*sp)[:0], plain)
		_, _ = conn.Write(sealed)
		putWireBuf(sp)
	}

	sendSession := func(conn *net.UDPConn, sid uint32, ciph *sessionCipher, plain []byte, isRepair bool) {
		if conn == nil {
			return
		}
		estLen := nonceSize + len(plain) + gcmTagSize
		if txRL != nil {
			if isRepair {
				txRL.wait(estLen)
			} else {
				txRL.debit(estLen)
			}
		}
		sp := getWireBuf()
		sealed := sealSession(ciph.c2s, (*sp)[:0], sid, ciph.cgen.next(), plain)
		_, _ = conn.Write(sealed)
		putWireBuf(sp)
	}

	deliverLocal := func(payload []byte) {
		if len(payload) <= flowHeaderLen {
			return
		}
		fid := binary.BigEndian.Uint16(payload[0:2])
		now := time.Now()
		stateMu.Lock()
		cf := flows[fid]
		var lp *net.UDPAddr
		if cf != nil {
			lp = cf.addr
			cf.lastActive = now.UnixNano()
		}
		lastLocal = now
		stateMu.Unlock()
		if lp != nil {
			_, _ = uc.WriteToUDP(payload[2:], lp)
		}
	}

	defer func() {
		stateMu.Lock()
		oldRC := rc
		rc = nil
		tx, rx := fecTx, fecRx
		fecTx, fecRx = nil, nil
		stateMu.Unlock()
		if oldRC != nil {
			_ = oldRC.Close()
		}
		if tx != nil {
			tx.close()
		}
		if rx != nil {
			rx.close()
		}
	}()

	doneCh := make(chan struct{})
	defer close(doneCh)

	go func() {
		select {
		case <-stopCh:
			_ = uc.Close()
			stateMu.Lock()
			oldRC := rc
			rc = nil
			stateMu.Unlock()
			if oldRC != nil {
				_ = oldRC.Close()
			}
		case <-doneCh:
		}
	}()

	startReader := func(conn *net.UDPConn) {
		go func() {
			defer func() {
				var oldTx *fecSender
				var oldRx *fecReceiver
				stateMu.Lock()
				if rc == conn {
					rc = nil
					established = false
					sessID = 0
					sessCiph = nil
					unackedSince = time.Time{}
					clientNonce = randomBytes(clientNonceLen)
					oldTx, oldRx = fecTx, fecRx
					fecTx, fecRx = nil, nil
				}
				stateMu.Unlock()
				_ = conn.Close()
				closeFECAsync(oldTx, oldRx)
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
				if n < 4 {
					continue
				}

				now := time.Now()
				prefix := binary.BigEndian.Uint32(buf[0:4])
				if prefix == 0 {
					plain, err := openHandshake(hk.hsS2C, plainBuf, buf[:n])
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
						match := rc == conn && active && !established && bytes.Equal(cNonce, clientNonce)
						if match {
							lastRx = now
						}
						stateMu.Unlock()
						if !match {
							continue
						}
						sendHandshake(conn, buildHandshakeInit(cNonce, sNonce, cookie, now))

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
						if rc != conn || !active || established || !bytes.Equal(cNonce, clientNonce) {
							stateMu.Unlock()
							continue
						}
						ciph, cerr := hk.deriveSessionCipher(newSID, cNonce, sNonce)
						if cerr != nil {
							stateMu.Unlock()
							continue
						}
						oldTx, oldRx := fecTx, fecRx
						sessID = newSID
						sessCiph = ciph
						rxReplay.reset()
						newRx := newFECReceiver(fecCfg.Reorder, deliverLocal)
						newTx := newFECSender(fecCfg, uint64(newSID)^uint64(now.UnixNano()), func(p []byte, isRepair bool) {
							sendSession(conn, newSID, ciph, p, isRepair)
						})
						fecRx = newRx
						fecTx = newTx
						established = true
						lastRx = now
						lastKA = now
						unackedSince = time.Time{}
						flushed := pending
						pending = nil
						stateMu.Unlock()
						closeFECAsync(oldTx, oldRx)
						log.Printf("pkt-relay udp-fec session %x established with %s", newSID, raddr)
						for _, pp := range flushed {
							wb := getWireBuf()
							fr := (*wb)[:2+len(pp.data)]
							binary.BigEndian.PutUint16(fr[0:2], pp.flowID)
							copy(fr[2:], pp.data)
							newTx.push(fr)
							putWireBuf(wb)
						}
					}
					continue
				}

				stateMu.Lock()
				if rc != conn {
					stateMu.Unlock()
					return
				}
				curSID := sessID
				curCiph := sessCiph
				curRx := fecRx
				stateMu.Unlock()
				if curCiph == nil || curRx == nil || prefix != curSID {
					continue
				}
				_, counter, plain, err := openSession(curCiph.s2c, plainBuf, buf[:n])
				if err != nil || len(plain) < 1 {
					continue
				}
				if !rxReplay.checkAndMark(counter) {
					continue
				}
				switch plain[0] {
				case pktKeepalive:
					stateMu.Lock()
					if rc == conn {
						lastRx = now
						unackedSince = time.Time{}
					}
					stateMu.Unlock()
				case pktFECSystematic, pktFECRepair:
					stateMu.Lock()
					if rc == conn {
						lastRx = now
						unackedSince = time.Time{}
					}
					stateMu.Unlock()
					curRx.onPacket(plain)
				}
			}
		}()
	}

	var dialMu sync.Mutex
	ensureConn := func() *net.UDPConn {
		stateMu.Lock()
		c := rc
		act := active
		stateMu.Unlock()
		if c != nil || !act {
			return c
		}
		dialMu.Lock()
		defer dialMu.Unlock()
		stateMu.Lock()
		if rc != nil || !active {
			c = rc
			stateMu.Unlock()
			return c
		}
		stateMu.Unlock()

		conn, derr := dialFn()
		if derr != nil {
			return nil
		}
		_ = conn.SetReadBuffer(wanSockBufBytes)
		_ = conn.SetWriteBuffer(wanSockBufBytes)

		stateMu.Lock()
		if !active || rc != nil {
			c = rc
			stateMu.Unlock()
			_ = conn.Close()
			return c
		}
		rc = conn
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
		if !active || established || rc != conn || (!force && now.Sub(lastHS) < 350*time.Millisecond) {
			stateMu.Unlock()
			return
		}
		lastHS = now
		n := append([]byte(nil), clientNonce...)
		stateMu.Unlock()
		sendHandshake(conn, buildHandshakeInit(n, nil, nil, now))
	}

	// On-demand handshake retry + keepalive + idle sleep + flow GC loop
	go func() {
		if idleTimeout <= 0 {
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
				if idleTimeout > 0 && active && !lastLocal.IsZero() && now.Sub(lastLocal) > idleTimeout {
					oldRC := rc
					rc = nil
					oldTx, oldRx := fecTx, fecRx
					active = false
					established = false
					sessID = 0
					sessCiph = nil
					unackedSince = time.Time{}
					fecTx, fecRx = nil, nil
					pending = nil
					clear(flows)
					stateMu.Unlock()
					if oldRC != nil {
						_ = oldRC.Close()
					}
					closeFECAsync(oldTx, oldRx)
					log.Printf("pkt-relay udp-fec client idle (%s), sleeping", idleTimeout)
					continue
				}
				act := active
				est := established
				conn := rc
				sid := sessID
				ciph := sessCiph
				var deadTx *fecSender
				var deadRx *fecReceiver
				dead := act && est && ((!unackedSince.IsZero() && now.Sub(unackedSince) >= timings.DeadLinkTimeout) || now.Sub(lastRx) >= timings.HardRxTimeout)
				if dead {
					established = false
					sessID = 0
					sessCiph = nil
					unackedSince = time.Time{}
					clientNonce = randomBytes(clientNonceLen)
					deadTx, deadRx = fecTx, fecRx
					fecTx, fecRx = nil, nil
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
				closeFECAsync(deadTx, deadRx)

				if !act {
					continue
				}
				if !est || conn == nil {
					maybeStartHandshake(false)
				} else if sendKA {
					sendSession(conn, sid, ciph, kaPkt, false)
				}
			}
		}
	}()

	log.Printf("pkt-relay udp-fec client %s -> %s (k=%d r=%d min-r=%d flush=%s reorder=%s max=%.0fMbps idle=%s)",
		uc.LocalAddr(), raddr, fecCfg.K, fecCfg.R, fecCfg.MinR, fecCfg.Flush, fecCfg.Reorder, fecCfg.MaxMbps, idleTimeout)

	buf := make([]byte, 2048)
	framed := make([]byte, 2048)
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
			clientNonce = randomBytes(clientNonceLen)
			lastHS = time.Time{}
			lastRx = now
			lastKA = time.Time{}
			unackedSince = time.Time{}
		}
		lastLocal = now
		est := established
		curTx := fecTx
		if !est || curTx == nil {
			if len(pending) < 16 {
				cp := make([]byte, n)
				copy(cp, buf[:n])
				pending = append(pending, pendingLocalPkt{flowID: flowID, data: cp})
			}
		} else if unackedSince.IsZero() {
			unackedSince = now
		}
		stateMu.Unlock()

		if !est || curTx == nil {
			maybeStartHandshake(waking)
			continue
		}
		binary.BigEndian.PutUint16(framed[0:2], flowID)
		copy(framed[2:2+n], buf[:n])
		curTx.push(framed[:2+n])
	}
}
