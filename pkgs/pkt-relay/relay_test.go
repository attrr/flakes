package main

import (
	"bytes"
	"encoding/binary"
	mrand "math/rand"
	"net"
	"sync"
	"testing"
	"time"
)

func TestCryptoPerSessionKeysAndReplayWindow(t *testing.T) {
	hk1, err := newHandshakeKeys([]byte("0123456789abcdef0123456789abcdef"))
	if err != nil {
		t.Fatal(err)
	}
	hk2, err := newHandshakeKeys([]byte("ffffffffffffffffffffffffffffffff"))
	if err != nil {
		t.Fatal(err)
	}

	// Handshake packet uses random 12B nonces: two seals of identical plaintext must differ.
	initPlain := buildHandshakeInit(randomBytes(clientNonceLen), nil, nil, time.Now())
	s1 := sealHandshake(hk1.hsC2S, nil, initPlain)
	s2 := sealHandshake(hk1.hsC2S, nil, initPlain)
	if bytes.Equal(s1, s2) {
		t.Fatal("handshake seals must use fresh random nonces")
	}
	gotInit, err := openHandshake(hk1.hsC2S, make([]byte, 256), s1)
	if err != nil || !bytes.Equal(gotInit, initPlain) {
		t.Fatalf("openHandshake failed: %v", err)
	}
	if _, err := openHandshake(hk2.hsC2S, make([]byte, 256), s1); err == nil {
		t.Fatal("wrong PSK accepted handshake")
	}

	// Per-session keys differ across serverNonce even for same PSK & sessID.
	cn := randomBytes(clientNonceLen)
	sn1 := randomBytes(serverNonceLen)
	sn2 := randomBytes(serverNonceLen)
	sc1, err := hk1.deriveSessionCipher(0x12345678, cn, sn1)
	if err != nil {
		t.Fatal(err)
	}
	sc2, err := hk1.deriveSessionCipher(0x12345678, cn, sn2)
	if err != nil {
		t.Fatal(err)
	}

	plain := []byte{pktRawData, 1, 2, 3, 4, 5}
	sealed := sealSession(sc1.c2s, make([]byte, 128), 0x12345678, 42, plain)
	sid, ctr, got, err := openSession(sc1.c2s, make([]byte, 128), sealed)
	if err != nil || sid != 0x12345678 || ctr != 42 || !bytes.Equal(got, plain) {
		t.Fatalf("openSession failed: sid=%x ctr=%d err=%v", sid, ctr, err)
	}
	if _, _, _, err := openSession(sc2.c2s, make([]byte, 128), sealed); err == nil {
		t.Fatal("session cipher from different serverNonce decrypted packet")
	}
	if _, _, _, err := openSession(sc1.s2c, make([]byte, 128), sealed); err == nil {
		t.Fatal("wrong direction key decrypted packet")
	}

	// 4096-bit anti-replay window
	var rw replayWindow
	if rw.checkAndMark(0) {
		t.Fatal("counter 0 must be rejected")
	}
	for c := uint64(1); c <= 5000; c++ {
		if !rw.checkAndMark(c) {
			t.Fatalf("fresh counter %d rejected", c)
		}
		if rw.checkAndMark(c) {
			t.Fatalf("duplicate counter %d accepted", c)
		}
	}
	if !rw.checkAndMark(7000) {
		t.Fatal("jump to 7000 failed")
	}
	if !rw.checkAndMark(5500) {
		t.Fatal("in-window out-of-order 5500 rejected (4096-bit window)")
	}
	if rw.checkAndMark(5500) {
		t.Fatal("duplicate out-of-order 5500 accepted")
	}
	if rw.checkAndMark(3000) {
		t.Fatal("previously seen 3000 accepted")
	}
	if rw.checkAndMark(2900) {
		t.Fatal("expired counter 2900 accepted")
	}
}

func TestHandshakeCookieAntiAmplification(t *testing.T) {
	hk, err := newHandshakeKeys([]byte("0123456789abcdef0123456789abcdef"))
	if err != nil {
		t.Fatal(err)
	}
	if handshakeChallengeLen > handshakeInitLen {
		t.Fatalf("challenge (%d) > init (%d): would amplify!", handshakeChallengeLen, handshakeInitLen)
	}
	if handshakeAcceptLen > handshakeInitLen {
		t.Fatalf("accept (%d) > init (%d): would amplify!", handshakeAcceptLen, handshakeInitLen)
	}

	now := time.Now()
	ipA := net.ParseIP("198.51.100.10")
	ipB := net.ParseIP("198.51.100.11")
	cn := randomBytes(clientNonceLen)
	sn := randomBytes(serverNonceLen)
	cookie := hk.makeCookie(ipA, cn, sn, now.Unix()/15)

	if !hk.verifyCookie(ipA, cn, sn, cookie[:], now) {
		t.Fatal("valid cookie rejected")
	}
	if hk.verifyCookie(ipB, cn, sn, cookie[:], now) {
		t.Fatal("cookie accepted for spoofed IP")
	}
	if hk.verifyCookie(ipA, cn, randomBytes(serverNonceLen), cookie[:], now) {
		t.Fatal("cookie accepted for mismatched serverNonce")
	}
	if hk.verifyCookie(ipA, cn, sn, cookie[:], now.Add(45*time.Second)) {
		t.Fatal("expired cookie accepted")
	}

	nc := newNonceReplayCache()
	if !nc.checkAndAdd(sn, now) {
		t.Fatal("fresh serverNonce rejected")
	}
	if nc.checkAndAdd(sn, now) {
		t.Fatal("replayed serverNonce accepted")
	}
	// A fresh serverNonce (e.g. client retrying after lost HandshakeAccept) must succeed immediately.
	if !nc.checkAndAdd(randomBytes(serverNonceLen), now) {
		t.Fatal("new serverNonce for retry rejected")
	}
}

func TestFECOrderedRecoveryAndTimeout(t *testing.T) {
	rng := mrand.New(mrand.NewSource(777))
	var wireMu sync.Mutex
	var wire [][]byte
	sender := newFECSender(fecConfig{
		K:     32,
		R:     88,
		MinR:  7,
		Flush: 50 * time.Millisecond,
	}, 12345, func(plain []byte, _ bool) {
		cp := make([]byte, len(plain))
		copy(cp, plain)
		wireMu.Lock()
		wire = append(wire, cp)
		wireMu.Unlock()
	})

	const totalPkts = 320 // 10 full groups of 32
	expected := make([][]byte, totalPkts)
	for i := 0; i < totalPkts; i++ {
		sz := 64 + (i*97)%1280
		p := make([]byte, sz)
		binary.BigEndian.PutUint32(p[0:4], uint32(i))
		for j := 4; j < sz; j++ {
			p[j] = byte((i + j) & 0xff)
		}
		expected[i] = p
		sender.push(p)
	}
	// Wait briefly for async repair worker to finish emitting all 10 groups, then close cleanly.
	time.Sleep(40 * time.Millisecond)
	sender.close()

	var mu sync.Mutex
	var got [][]byte
	rx := newFECReceiver(15*time.Millisecond, func(p []byte) {
		mu.Lock()
		got = append(got, p)
		mu.Unlock()
	})
	defer rx.close()

	wireMu.Lock()
	snapshot := append([][]byte(nil), wire...)
	wireMu.Unlock()

	// Simulate 60% uniform loss on wire packets
	for _, wp := range snapshot {
		if rng.Float64() < 0.60 {
			continue
		}
		rx.onPacket(wp)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(got) != totalPkts {
		t.Fatalf("got %d/%d packets under 60%% loss", len(got), totalPkts)
	}
	for i := 0; i < totalPkts; i++ {
		if !bytes.Equal(got[i], expected[i]) {
			t.Fatalf("packet %d mismatch or out-of-order (got seq=%d)", i, binary.BigEndian.Uint32(got[i][0:4]))
		}
	}
}

func TestFECGIDWrapAndMalformedRepairNoPanic(t *testing.T) {
	var mu sync.Mutex
	var got []uint32
	rx := newFECReceiver(15*time.Millisecond, func(p []byte) {
		mu.Lock()
		got = append(got, binary.BigEndian.Uint32(p[0:4]))
		mu.Unlock()
	})
	defer rx.close()

	// Malformed repair with mask bit >= actualK must be rejected cleanly without panicking.
	bad := make([]byte, repPlainHdr+2+16)
	bad[0] = pktFECRepair
	binary.BigEndian.PutUint32(bad[1:5], 1)
	bad[5] = 4 // actualK = 4
	binary.BigEndian.PutUint64(bad[6:14], uint64(1)<<5)
	binary.BigEndian.PutUint16(bad[14:16], 16)
	rx.onPacket(bad)

	// Simulate systematic packets wrapping across uint32 max: 0xfffffffe -> 0xffffffff -> 1 -> 2
	gids := []uint32{0xfffffffe, 0xffffffff, 1, 2}
	for idx, g := range gids {
		pkt := make([]byte, sysPlainHdr+8)
		pkt[0] = pktFECSystematic
		binary.BigEndian.PutUint32(pkt[1:5], g)
		pkt[5] = 0
		if idx > 0 {
			pkt[6] = 1 // prevK = 1 so previous group advances immediately without waiting for repair!
		}
		binary.BigEndian.PutUint16(pkt[7:9], 8)
		binary.BigEndian.PutUint32(pkt[9:13], uint32(idx+100))
		rx.onPacket(pkt)
	}

	mu.Lock()
	defer mu.Unlock()
	want := []uint32{100, 101, 102, 103}
	if len(got) != len(want) {
		t.Fatalf("wraparound got %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("wraparound[%d] = %d, want %d", i, got[i], want[i])
		}
	}
}

func TestFECMissingGroupTimeoutSkip(t *testing.T) {
	var wireMu sync.Mutex
	var wire [][]byte
	sender := newFECSender(fecConfig{
		K:     4,
		R:     4,
		MinR:  2,
		Flush: 50 * time.Millisecond,
	}, 99, func(plain []byte, _ bool) {
		cp := make([]byte, len(plain))
		copy(cp, plain)
		wireMu.Lock()
		wire = append(wire, cp)
		wireMu.Unlock()
	})

	for i := 0; i < 12; i++ {
		p := make([]byte, 32)
		binary.BigEndian.PutUint32(p[0:4], uint32(i))
		sender.push(p)
	}
	time.Sleep(25 * time.Millisecond)
	sender.close()

	var mu sync.Mutex
	var seqs []uint32
	rx := newFECReceiver(12*time.Millisecond, func(p []byte) {
		mu.Lock()
		seqs = append(seqs, binary.BigEndian.Uint32(p[0:4]))
		mu.Unlock()
	})
	defer rx.close()

	wireMu.Lock()
	snapshot := append([][]byte(nil), wire...)
	wireMu.Unlock()

	// Drop ALL packets of gid=2 completely
	for _, wp := range snapshot {
		gid := binary.BigEndian.Uint32(wp[1:5])
		if gid == 2 {
			continue
		}
		rx.onPacket(wp)
	}

	time.Sleep(35 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	want := []uint32{0, 1, 2, 3, 8, 9, 10, 11}
	if len(seqs) != len(want) {
		t.Fatalf("got seqs %v, want %v", seqs, want)
	}
	for i := range want {
		if seqs[i] != want[i] {
			t.Fatalf("at %d: got %d, want %d (all=%v)", i, seqs[i], want[i], seqs)
		}
	}
}

func TestUDPFECFullLoopbackAndAntiAmplification(t *testing.T) {
	psk := []byte("super-secret-test-psk-32-bytes!!")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}

	upConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer upConn.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := upConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = upConn.WriteToUDP(buf[:n], addr)
		}
	}()

	srvWire, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	go func() {
		_ = serveUDPFEC(srvWire, upConn.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 8, R: 8, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, stopCh)
	}()

	cliLocal, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		_ = dialUDPFEC(cliLocal, srvWire.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 8, R: 8, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 90*time.Second, stopCh)
	}()

	time.Sleep(120 * time.Millisecond)

	// 1) Unauthenticated garbage -> 0 replies (0x)
	// 2) Unknown non-zero sessID (simulating replayed keepalive after server restart) -> 0 replies (0x)
	attacker, err := net.DialUDP("udp", nil, srvWire.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer attacker.Close()
	_, _ = attacker.Write([]byte("spoofed-amplification-probe-payload-1234567890"))
	fakeKeepalive := make([]byte, 29)
	binary.BigEndian.PutUint32(fakeKeepalive[0:4], 0xdeadbeef)
	_, _ = attacker.Write(fakeKeepalive)
	_ = attacker.SetReadDeadline(time.Now().Add(40 * time.Millisecond))
	var attBuf [128]byte
	if n, err := attacker.Read(attBuf[:]); err == nil {
		t.Fatalf("attacker received %d bytes from unauthenticated/unknown-session packet!", n)
	}

	// Authenticated roundtrip
	app, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app.Close()

	for i := 0; i < 16; i++ {
		msg := make([]byte, 100+i*10)
		binary.BigEndian.PutUint32(msg[0:4], uint32(i))
		if _, err := app.Write(msg); err != nil {
			t.Fatal(err)
		}
		_ = app.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
		rbuf := make([]byte, 2048)
		rn, err := app.Read(rbuf)
		if err != nil {
			t.Fatalf("echo %d failed: %v", i, err)
		}
		if !bytes.Equal(rbuf[:rn], msg) {
			t.Fatalf("echo %d payload mismatch", i)
		}
	}
}

func TestICMPPktBuildersV4AndV6(t *testing.T) {
	payload := []byte("hello-icmp")
	p4 := buildICMPEcho(icmpv4EchoRequest, 0x1234, 7, payload, false)
	if p4[0] != icmpv4EchoRequest || icmpChecksum(p4) != 0 {
		t.Fatalf("invalid ICMPv4 packet checksum/type: %x", p4)
	}
	ip4 := make([]byte, 20+len(p4))
	ip4[0] = 0x45
	ip4[9] = 1
	copy(ip4[20:], p4)
	stripped4, ok := stripICMP(ip4, false)
	if !ok || !bytes.Equal(stripped4, p4) {
		t.Fatalf("stripICMP v4 failed")
	}

	p6 := buildICMPEcho(icmpv6EchoRequest, 0x5678, 9, payload, true)
	if p6[0] != icmpv6EchoRequest || p6[2] != 0 || p6[3] != 0 {
		t.Fatalf("unexpected ICMPv6 header: %x", p6[:8])
	}
	stripped6, ok := stripICMP(p6, true)
	if !ok || !bytes.Equal(stripped6, p6) {
		t.Fatalf("stripICMP v6 failed")
	}
}

func TestUDPFECIPv6LoopbackRoundtrip(t *testing.T) {
	psk := []byte("super-secret-test-psk-32-bytes!!")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}
	upConn, err := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback, Port: 0})
	if err != nil {
		t.Skipf("IPv6 loopback unavailable: %v", err)
	}
	defer upConn.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := upConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = upConn.WriteToUDP(buf[:n], addr)
		}
	}()

	srvWire, err := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback, Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	go func() {
		_ = serveUDPFEC(srvWire, upConn.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, stopCh)
	}()

	cliLocal, err := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback, Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		_ = dialUDPFEC(cliLocal, srvWire.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 90*time.Second, stopCh)
	}()

	time.Sleep(120 * time.Millisecond)
	app, err := net.DialUDP("udp6", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app.Close()

	msg := []byte("ipv6-fec-roundtrip-payload-1234567890")
	if _, err := app.Write(msg); err != nil {
		t.Fatal(err)
	}
	_ = app.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	rbuf := make([]byte, 2048)
	rn, err := app.Read(rbuf)
	if err != nil || !bytes.Equal(rbuf[:rn], msg) {
		t.Fatalf("ipv6 echo failed: n=%d err=%v", rn, err)
	}
}

func TestUDPFECMultiLocalFlows(t *testing.T) {
	psk := []byte("super-secret-test-psk-32-bytes!!")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}

	upConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer upConn.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := upConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = upConn.WriteToUDP(buf[:n], addr)
		}
	}()

	srvWire, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	go func() {
		_ = serveUDPFEC(srvWire, upConn.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, stopCh)
	}()

	cliLocal, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		_ = dialUDPFEC(cliLocal, srvWire.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 90*time.Second, stopCh)
	}()
	time.Sleep(120 * time.Millisecond)

	app1, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app1.Close()
	app2, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}

	m1 := []byte("flow-1-persistent-connection-payload")
	m2 := []byte("flow-2-ephemeral-delay-probe-payload")
	_, _ = app1.Write(m1)
	_, _ = app2.Write(m2)

	rb := make([]byte, 2048)
	_ = app1.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	n1, err := app1.Read(rb)
	if err != nil || !bytes.Equal(rb[:n1], m1) {
		t.Fatalf("app1 first echo failed: n=%d err=%v", n1, err)
	}
	_ = app2.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	n2, err := app2.Read(rb)
	if err != nil || !bytes.Equal(rb[:n2], m2) {
		t.Fatalf("app2 echo failed: n=%d err=%v", n2, err)
	}
	_ = app2.Close()

	m1b := []byte("flow-1-after-flow-2-closed-still-alive")
	_, _ = app1.Write(m1b)
	_ = app1.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	n1b, err := app1.Read(rb)
	if err != nil || !bytes.Equal(rb[:n1b], m1b) {
		t.Fatalf("app1 post-close echo failed: n=%d err=%v", n1b, err)
	}
}

func TestUDPFECOnDemandSilenceAndWake(t *testing.T) {
	psk := []byte("super-secret-test-psk-32-bytes!!")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}

	// Raw UDP listener acting as WAN peer to prove ZERO packets are sent while dormant.
	wanProbe, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer wanProbe.Close()

	cliLocal, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	go func() {
		_ = dialUDPFEC(cliLocal, wanProbe.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 200*time.Millisecond, stopCh)
	}()

	// 1) Must send 0 WAN packets while dormant at startup.
	_ = wanProbe.SetReadDeadline(time.Now().Add(150 * time.Millisecond))
	var b [256]byte
	if n, _, err := wanProbe.ReadFromUDP(b[:]); err == nil {
		t.Fatalf("on-demand client leaked %d WAN bytes while dormant!", n)
	}

	// 2) Local datagram must immediately wake the client and emit HandshakeInit.
	app, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app.Close()
	_, _ = app.Write([]byte("wake-up-packet-1"))
	_ = wanProbe.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	n, addr1, err := wanProbe.ReadFromUDP(b[:])
	if err != nil || n == 0 {
		t.Fatalf("client failed to wake on local traffic: n=%d err=%v", n, err)
	}

	// 3) After idleTimeout (200ms) + ticker (400ms), client must sleep, close WAN socket, and stay silent.
	time.Sleep(650 * time.Millisecond)
	// Drain any retry emitted before sleep took effect.
	for {
		_ = wanProbe.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
		if _, _, err := wanProbe.ReadFromUDP(b[:]); err != nil {
			break
		}
	}
	_ = wanProbe.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	if n, _, err := wanProbe.ReadFromUDP(b[:]); err == nil {
		t.Fatalf("sleeping client leaked %d WAN bytes after idle timeout!", n)
	}

	// 4) Second wake-up must open a fresh WAN socket (new ephemeral port) and emit HandshakeInit again.
	_, _ = app.Write([]byte("wake-up-packet-2"))
	_ = wanProbe.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	n2, addr2, err := wanProbe.ReadFromUDP(b[:])
	if err != nil || n2 == 0 {
		t.Fatalf("client failed second wake-up: n=%d err=%v", n2, err)
	}
	if addr2.Port == addr1.Port {
		t.Logf("note: OS reused ephemeral port %d on re-dial (rare)", addr2.Port)
	}
}

func TestUDPFECKeepaliveToleratesSlowRTTAndSingleDrop(t *testing.T) {
	psk := []byte("super-secret-test-psk-32-bytes!!")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}

	upConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer upConn.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := upConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = upConn.WriteToUDP(buf[:n], addr)
		}
	}()

	srvWire, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	go func() {
		_ = serveUDPFEC(srvWire, upConn.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, stopCh)
	}()

	// Proxy between client and server to observe sessIDs, delay packets (> Tick), drop first keepalive, and later blackhole.
	proxyCli, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer proxyCli.Close()
	proxySrv, err := net.DialUDP("udp", nil, srvWire.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer proxySrv.Close()

	var pmu sync.Mutex
	var cliAddr *net.UDPAddr
	var seenSID uint32
	var hsCountAfterEstablish int
	var dropFirstSessionPkt bool
	var droppedOnce bool
	var blackhole bool

	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := proxyCli.ReadFromUDP(buf)
			if err != nil {
				return
			}
			cp := append([]byte(nil), buf[:n]...)
			pmu.Lock()
			cliAddr = addr
			bh := blackhole
			drop := false
			if len(cp) >= 4 {
				pfx := binary.BigEndian.Uint32(cp[0:4])
				if pfx != 0 {
					if seenSID == 0 {
						seenSID = pfx
					}
					if dropFirstSessionPkt && !droppedOnce {
						droppedOnce = true
						drop = true
					}
				} else if seenSID != 0 {
					hsCountAfterEstablish++
				}
			}
			pmu.Unlock()
			if bh || drop {
				continue
			}
			go func(pkt []byte) {
				time.Sleep(45 * time.Millisecond) // 90ms RTT > 25ms Tick
				_, _ = proxySrv.Write(pkt)
			}(cp)
		}
	}()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, err := proxySrv.Read(buf)
			if err != nil {
				return
			}
			cp := append([]byte(nil), buf[:n]...)
			pmu.Lock()
			dst := cliAddr
			bh := blackhole
			pmu.Unlock()
			if bh || dst == nil {
				continue
			}
			go func(pkt []byte, to *net.UDPAddr) {
				time.Sleep(45 * time.Millisecond)
				_, _ = proxyCli.WriteToUDP(pkt, to)
			}(cp, dst)
		}
	}()

	cliLocal, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	timings := clientTimings{
		Tick:              25 * time.Millisecond,
		KeepaliveInterval: 100 * time.Millisecond,
		KeepaliveRetry:    60 * time.Millisecond,
		DeadLinkTimeout:   350 * time.Millisecond,
		HardRxTimeout:     1000 * time.Millisecond,
	}
	go func() {
		_ = dialUDPFECWithOptions(cliLocal, proxyCli.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 5*time.Second, timings, nil, stopCh)
	}()

	app, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app.Close()

	// Wake up and establish initial session.
	msg1 := []byte("keepalive-stability-initial")
	_, _ = app.Write(msg1)
	rb := make([]byte, 2048)
	_ = app.SetReadDeadline(time.Now().Add(800 * time.Millisecond))
	rn, err := app.Read(rb)
	if err != nil || !bytes.Equal(rb[:rn], msg1) {
		t.Fatalf("initial echo failed: n=%d err=%v", rn, err)
	}

	// Arm single keepalive drop, then stay idle across multiple keepalive intervals (~450ms).
	pmu.Lock()
	dropFirstSessionPkt = true
	pmu.Unlock()
	time.Sleep(450 * time.Millisecond)

	pmu.Lock()
	hsAfter := hsCountAfterEstablish
	didDrop := droppedOnce
	pmu.Unlock()
	if !didDrop {
		t.Fatal("expected at least one keepalive packet to be sent and dropped")
	}
	if hsAfter != 0 {
		t.Fatalf("healthy session was falsely reset during slow-RTT/dropped keepalive (%d re-handshakes)", hsAfter)
	}

	// Verify session still carries traffic cleanly without re-handshaking.
	msg2 := []byte("keepalive-stability-after-idle")
	_, _ = app.Write(msg2)
	_ = app.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	rn, err = app.Read(rb)
	if err != nil || !bytes.Equal(rb[:rn], msg2) {
		t.Fatalf("post-idle echo failed: n=%d err=%v", rn, err)
	}

	// Now blackhole WAN and confirm dead-link detection triggers a fresh handshake.
	pmu.Lock()
	blackhole = true
	pmu.Unlock()
	time.Sleep(600 * time.Millisecond)
	pmu.Lock()
	hsDead := hsCountAfterEstablish
	pmu.Unlock()
	if hsDead == 0 {
		t.Fatal("dead link failed to trigger re-handshake after DeadLinkTimeout")
	}
}

func TestUDPFECReaderExitSelfHeals(t *testing.T) {
	psk := []byte("super-secret-test-psk-32-bytes!!")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}

	upConn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer upConn.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := upConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = upConn.WriteToUDP(buf[:n], addr)
		}
	}()

	srvWire, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)
	go func() {
		_ = serveUDPFEC(srvWire, upConn.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, stopCh)
	}()

	cliLocal, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}

	var dialMu sync.Mutex
	var dialed []*net.UDPConn
	dialFn := func() (*net.UDPConn, error) {
		c, err := net.DialUDP("udp", nil, srvWire.LocalAddr().(*net.UDPAddr))
		if err == nil {
			dialMu.Lock()
			dialed = append(dialed, c)
			dialMu.Unlock()
		}
		return c, err
	}

	timings := defaultClientTimings()
	timings.Tick = 50 * time.Millisecond
	go func() {
		_ = dialUDPFECWithOptions(cliLocal, srvWire.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 90*time.Second, timings, dialFn, stopCh)
	}()

	app, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app.Close()

	// 1) Initial traffic establishes WAN socket #1.
	m1 := []byte("before-wan-socket-error")
	_, _ = app.Write(m1)
	rb := make([]byte, 2048)
	_ = app.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	rn, err := app.Read(rb)
	if err != nil || !bytes.Equal(rb[:rn], m1) {
		t.Fatalf("first echo failed: n=%d err=%v", rn, err)
	}

	// 2) Simulate fatal WAN read error (e.g. ENETUNREACH on PPPoE redial) by closing socket #1.
	dialMu.Lock()
	if len(dialed) != 1 {
		dialMu.Unlock()
		t.Fatalf("expected 1 dialed socket, got %d", len(dialed))
	}
	firstConn := dialed[0]
	dialMu.Unlock()
	_ = firstConn.Close()
	time.Sleep(40 * time.Millisecond)

	// 3) Client must self-heal by clearing dead rc, re-dialing socket #2, re-handshaking, and relaying echo #2.
	m2 := []byte("after-wan-socket-self-heal")
	_, _ = app.Write(m2)
	_ = app.SetReadDeadline(time.Now().Add(800 * time.Millisecond))
	rn, err = app.Read(rb)
	if err != nil || !bytes.Equal(rb[:rn], m2) {
		t.Fatalf("post-recovery echo failed: n=%d err=%v", rn, err)
	}
	dialMu.Lock()
	totalDials := len(dialed)
	dialMu.Unlock()
	if totalDials < 2 {
		t.Fatalf("expected re-dial after reader exit, got %d dials", totalDials)
	}
}

func TestAdaptiveFECCurveAndTracker(t *testing.T) {
	// Curve sanity for K=32, minR=4, maxR=88
	r0 := computeAdaptiveR(32, 0.0, 4, 88)
	r5 := computeAdaptiveR(32, 0.05, 4, 88)
	r20 := computeAdaptiveR(32, 0.20, 4, 88)
	r50 := computeAdaptiveR(32, 0.50, 4, 88)
	r65 := computeAdaptiveR(32, 0.65, 4, 88)
	if r0 != 4 {
		t.Fatalf("0%% loss: want 4, got %d", r0)
	}
	if !(r0 < r5 && r5 < r20 && r20 < r50 && r50 < r65 && r65 == 88) {
		t.Fatalf("non-monotonic or bad bounds: r0=%d r5=%d r20=%d r50=%d r65=%d", r0, r5, r20, r50, r65)
	}
	if r5 > 12 {
		t.Fatalf("5%% loss should stay lean, got R=%d", r5)
	}
	if r50 < 50 || r50 > 70 {
		t.Fatalf("50%% loss unexpected R=%d", r50)
	}

	// Feedback wire round-trip
	fb := buildFECFeedback(523456, 3)
	ppm, unrec, ok := parseFECFeedback(fb)
	if !ok || ppm != 523456 || unrec != 3 {
		t.Fatalf("feedback roundtrip mismatch: ok=%v ppm=%d unrec=%d", ok, ppm, unrec)
	}
	if _, _, ok := parseFECFeedback([]byte{pktFECFeedback, 1, 2}); ok {
		t.Fatal("short feedback must fail")
	}

	// fecLossTracker exact ~50% loss measurement
	var lt fecLossTracker
	t0 := time.Now()
	if send, _, _ := lt.recordRx(1, t0); send {
		t.Fatal("first packet should not emit feedback")
	}
	// Receive only even counters 2..100 (50 received out of 100 expected => ~50% loss).
	for c := uint64(2); c <= 98; c += 2 {
		if send, _, _ := lt.recordRx(c, t0.Add(100*time.Millisecond)); send {
			t.Fatal("should not emit before fecFeedbackInterval")
		}
	}
	lt.recordUnrecov()
	send, ppm, unrec := lt.recordRx(100, t0.Add(fecFeedbackInterval))
	if !send {
		t.Fatal("expected feedback emission after interval + min samples")
	}
	// expected = 100-1 = 99, rx = 50 => lost = 49 => 494949 ppm
	if ppm < 480_000 || ppm > 510_000 || unrec != 1 {
		t.Fatalf("unexpected loss feedback: ppm=%d unrec=%d", ppm, unrec)
	}
}

func TestAdaptiveFECSenderFastUpSlowDownAndStaleRevert(t *testing.T) {
	s := newFECSender(fecConfig{
		K:            32,
		R:            88,
		MinR:         7,
		Adaptive:     true,
		AdaptiveMinR: 4,
		Flush:        10 * time.Millisecond,
	}, 42, func([]byte, bool) {})
	defer s.close()

	// Starts at safe ceiling R=88 before first feedback.
	if got := s.effectiveR(); got != 88 {
		t.Fatalf("initial effectiveR want 88, got %d", got)
	}

	t0 := time.Now()
	// First feedback: 0% loss -> drops to AdaptiveMinR=4.
	s.onFeedback(0, 0, t0)
	if got := s.effectiveR(); got != 4 {
		t.Fatalf("after 0%% loss want 4, got %d", got)
	}

	// Sudden spike to 55% loss -> fast-up (0.7*0.55 = 0.385 -> R >= 38) in a single tick!
	s.onFeedback(550_000, 1, t0.Add(500*time.Millisecond))
	rSpike := s.effectiveR()
	if rSpike < 40 {
		t.Fatalf("expected fast-up R>=40 on 55%%+unrecov spike, got %d", rSpike)
	}

	// Recovery to 0% loss -> slow-down: 1 tick should NOT collapse back to 4.
	s.onFeedback(0, 0, t0.Add(1000*time.Millisecond))
	rDecay1 := s.effectiveR()
	if rDecay1 >= rSpike || rDecay1 <= 15 {
		t.Fatalf("expected gradual decay from %d, got %d", rSpike, rDecay1)
	}

	// Stale feedback (>3s without feedback) reverts halfway back toward ceiling R=88.
	s.maybeRevertStaleFeedback(t0.Add(1000*time.Millisecond + fecFeedbackStaleAfter + 10*time.Millisecond))
	rRevert := s.effectiveR()
	if rRevert <= rDecay1 {
		t.Fatalf("expected stale revert > %d, got %d", rDecay1, rRevert)
	}

	// Static mode ignores feedback completely.
	staticSender := newFECSender(fecConfig{
		K:            32,
		R:            88,
		MinR:         7,
		Adaptive:     false,
		AdaptiveMinR: 4,
		Flush:        10 * time.Millisecond,
	}, 42, func([]byte, bool) {})
	defer staticSender.close()
	staticSender.onFeedback(0, 0, t0)
	if got := staticSender.effectiveR(); got != 88 {
		t.Fatalf("static mode must stay at 88, got %d", got)
	}
}

func TestUDPFECDeadLinkRotatesSocket(t *testing.T) {
	psk := []byte("0123456789abcdef0123456789abcdef")
	hk, err := newHandshakeKeys(psk)
	if err != nil {
		t.Fatal(err)
	}

	// Upstream UDP echo server
	echo, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := echo.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = echo.WriteToUDP(buf[:n], addr)
		}
	}()

	srvWire, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	stopCh := make(chan struct{})
	defer close(stopCh)

	go func() {
		_ = serveUDPFEC(srvWire, echo.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, stopCh)
	}()

	// Proxy that can blackhole traffic for the first client source port while letting a fresh source port through.
	proxy, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	var blackholeMu sync.Mutex
	blackholePort := 0
	var clientAddr *net.UDPAddr
	srvConn, err := net.DialUDP("udp", nil, srvWire.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer srvConn.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := proxy.ReadFromUDP(buf)
			if err != nil {
				return
			}
			blackholeMu.Lock()
			bp := blackholePort
			if bp != 0 && addr.Port == bp {
				blackholeMu.Unlock()
				continue
			}
			clientAddr = addr
			blackholeMu.Unlock()
			_, _ = srvConn.Write(buf[:n])
		}
	}()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, err := srvConn.Read(buf)
			if err != nil {
				return
			}
			blackholeMu.Lock()
			ca := clientAddr
			bp := blackholePort
			blackholeMu.Unlock()
			if ca != nil && (bp == 0 || ca.Port != bp) {
				_, _ = proxy.WriteToUDP(buf[:n], ca)
			}
		}
	}()

	cliLocal, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer cliLocal.Close()

	var dialMu sync.Mutex
	var dialedPorts []int
	dialFn := func() (*net.UDPConn, error) {
		c, err := net.DialUDP("udp", nil, proxy.LocalAddr().(*net.UDPAddr))
		if err == nil {
			dialMu.Lock()
			dialedPorts = append(dialedPorts, c.LocalAddr().(*net.UDPAddr).Port)
			dialMu.Unlock()
		}
		return c, err
	}

	timings := clientTimings{
		Tick:              25 * time.Millisecond,
		KeepaliveInterval: 60 * time.Millisecond,
		KeepaliveRetry:    40 * time.Millisecond,
		DeadLinkTimeout:   180 * time.Millisecond,
		HardRxTimeout:     300 * time.Millisecond,
	}
	go func() {
		_ = dialUDPFECWithOptions(cliLocal, proxy.LocalAddr().(*net.UDPAddr), hk, fecConfig{
			K: 4, R: 4, MinR: 2, Flush: 3 * time.Millisecond, Reorder: 10 * time.Millisecond,
		}, 90*time.Second, timings, dialFn, stopCh)
	}()

	app, err := net.DialUDP("udp", nil, cliLocal.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer app.Close()

	// 1) Establish session on source port #1.
	m1 := []byte("before-5tuple-blackhole")
	_, _ = app.Write(m1)
	rb := make([]byte, 2048)
	_ = app.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	rn, err := app.Read(rb)
	if err != nil || !bytes.Equal(rb[:rn], m1) {
		t.Fatalf("first echo failed: n=%d err=%v", rn, err)
	}

	// 2) Blackhole ONLY source port #1 (simulating ISP/NAT 5-tuple blackhole).
	dialMu.Lock()
	if len(dialedPorts) != 1 {
		dialMu.Unlock()
		t.Fatalf("expected 1 initial dial, got %d", len(dialedPorts))
	}
	port1 := dialedPorts[0]
	dialMu.Unlock()

	blackholeMu.Lock()
	blackholePort = port1
	blackholeMu.Unlock()

	// Wait for dead-link timeout to rotate to a new UDP source port and re-establish.
	deadline := time.Now().Add(2 * time.Second)
	recovered := false
	for time.Now().Before(deadline) {
		m2 := []byte("after-5tuple-rotation")
		_, _ = app.Write(m2)
		_ = app.SetReadDeadline(time.Now().Add(150 * time.Millisecond))
		rn, err = app.Read(rb)
		if err == nil && bytes.Equal(rb[:rn], m2) {
			recovered = true
			break
		}
	}
	if !recovered {
		t.Fatal("client failed to recover by rotating UDP source port after 5-tuple blackhole")
	}

	dialMu.Lock()
	defer dialMu.Unlock()
	if len(dialedPorts) < 2 || dialedPorts[len(dialedPorts)-1] == port1 {
		t.Fatalf("expected a new source port after dead-link rotation, got ports=%v", dialedPorts)
	}
}
