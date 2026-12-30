package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

const (
	pktHandshakeInit      byte = 0x01
	pktHandshakeChallenge byte = 0x02
	pktHandshakeAccept    byte = 0x03
	pktRawData            byte = 0x10
	pktFECSystematic      byte = 0x11
	pktFECRepair          byte = 0x12
	pktKeepalive          byte = 0x13
	pktFECFeedback        byte = 0x14

	// Handshake wire format: [0x00000000 (4B)][randNonce (12B)][AEAD(plain)]
	// Session wire format:   [sessID (4B != 0)][counter (8B)][AEAD(plain)]
	hsPrefixSize   = 4
	nonceSize      = 12
	gcmTagSize     = 16
	cookieSize     = 32
	clientNonceLen = 16
	serverNonceLen = 16

	// Strict <= 1.0x anti-amplification sizes:
	//   Init plaintext:      [type(1)][hasCookie(1)][ts(8)][cNonce(16)][sNonce(16)][cookie(32)] = 74B (106B wire)
	//   Challenge plaintext: [type(1)][cNonce(16)][sNonce(16)][cookie(32)]                     = 65B (97B wire, 0.91x)
	//   Accept plaintext:    [type(1)][sessID(4)][cNonce(16)][sNonce(16)]                      = 37B (69B wire, 0.65x)
	handshakeInitLen      = 1 + 1 + 8 + clientNonceLen + serverNonceLen + cookieSize
	handshakeChallengeLen = 1 + clientNonceLen + serverNonceLen + cookieSize
	handshakeAcceptLen    = 1 + 4 + clientNonceLen + serverNonceLen

	// 4096-bit WireGuard-style sliding anti-replay bitmap (~34 full K=32,R=88 FEC groups).
	replayWords = 64
	replayBits  = replayWords * 64
)

var (
	errShortPacket  = errors.New("short packet")
	errAuthFailed   = errors.New("auth failed")
	errBadTimestamp = errors.New("timestamp out of range")
)

type handshakeKeys struct {
	psk       []byte
	hsC2S     cipher.AEAD
	hsS2C     cipher.AEAD
	cookieKey [32]byte
}

func newHandshakeKeys(psk []byte) (*handshakeKeys, error) {
	derive := func(label string) [32]byte {
		h := sha256.New()
		h.Write([]byte("pkt-relay-v2:"))
		h.Write([]byte(label))
		h.Write([]byte{0})
		h.Write(psk)
		var out [32]byte
		copy(out[:], h.Sum(nil))
		return out
	}

	kC2S := derive("hs-c2s-aes128")
	kS2C := derive("hs-s2c-aes128")
	kCookie := derive("cookie-hmac")

	a1, err := newAESGCM(kC2S[:16])
	if err != nil {
		return nil, err
	}
	a2, err := newAESGCM(kS2C[:16])
	if err != nil {
		return nil, err
	}
	pskCopy := append([]byte(nil), psk...)
	return &handshakeKeys{
		psk:       pskCopy,
		hsC2S:     a1,
		hsS2C:     a2,
		cookieKey: kCookie,
	}, nil
}

func newAESGCM(key16 []byte) (cipher.AEAD, error) {
	b, err := aes.NewCipher(key16)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(b)
}

type sessionCipher struct {
	c2s  cipher.AEAD
	s2c  cipher.AEAD
	cgen counterGen
}

// deriveSessionCipher derives fresh per-session directional AES-128-GCM keys bound to
// (psk, sessID, clientNonce, serverNonce), eliminating nonce reuse across restarts/clock steps.
func (hk *handshakeKeys) deriveSessionCipher(sessID uint32, clientNonce, serverNonce []byte) (*sessionCipher, error) {
	deriveDir := func(dir string) [32]byte {
		h := sha256.New()
		h.Write([]byte("pkt-relay-v2:sess:"))
		h.Write([]byte(dir))
		h.Write([]byte{0})
		h.Write(hk.psk)
		var sid [4]byte
		binary.BigEndian.PutUint32(sid[:], sessID)
		h.Write(sid[:])
		h.Write(clientNonce)
		h.Write(serverNonce)
		var out [32]byte
		copy(out[:], h.Sum(nil))
		return out
	}

	kC2S := deriveDir("c2s")
	kS2C := deriveDir("s2c")
	a1, err := newAESGCM(kC2S[:16])
	if err != nil {
		return nil, err
	}
	a2, err := newAESGCM(kS2C[:16])
	if err != nil {
		return nil, err
	}
	return &sessionCipher{c2s: a1, s2c: a2}, nil
}

// sealHandshake writes [0x00000000(4)][randNonce(12)][ciphertext+tag] into dst.
func sealHandshake(aead cipher.AEAD, dst, plain []byte) []byte {
	hdrLen := hsPrefixSize + nonceSize
	if cap(dst) < hdrLen+len(plain)+gcmTagSize {
		dst = make([]byte, hdrLen, hdrLen+len(plain)+gcmTagSize)
	} else {
		dst = dst[:hdrLen]
	}
	dst[0], dst[1], dst[2], dst[3] = 0, 0, 0, 0
	_, _ = rand.Read(dst[hsPrefixSize:hdrLen])
	return aead.Seal(dst, dst[hsPrefixSize:hdrLen], plain, dst[:hdrLen])
}

// openHandshake decrypts a handshake packet whose first 4 bytes are 0.
func openHandshake(aead cipher.AEAD, dst, pkt []byte) ([]byte, error) {
	hdrLen := hsPrefixSize + nonceSize
	if len(pkt) < hdrLen+gcmTagSize+1 {
		return nil, errShortPacket
	}
	if binary.BigEndian.Uint32(pkt[0:4]) != 0 {
		return nil, errAuthFailed
	}
	plain, err := aead.Open(dst[:0], pkt[hsPrefixSize:hdrLen], pkt[hdrLen:], pkt[:hdrLen])
	if err != nil {
		return nil, errAuthFailed
	}
	return plain, nil
}

// sealSession writes [sessID(4)][counter(8)][ciphertext+tag] into dst.
func sealSession(aead cipher.AEAD, dst []byte, sessID uint32, counter uint64, plain []byte) []byte {
	if cap(dst) < nonceSize+len(plain)+gcmTagSize {
		dst = make([]byte, nonceSize, nonceSize+len(plain)+gcmTagSize)
	} else {
		dst = dst[:nonceSize]
	}
	binary.BigEndian.PutUint32(dst[0:4], sessID)
	binary.BigEndian.PutUint64(dst[4:12], counter)
	return aead.Seal(dst, dst[:nonceSize], plain, dst[:nonceSize])
}

// openSession decrypts a session packet using its per-session AEAD.
func openSession(aead cipher.AEAD, dst, pkt []byte) (uint32, uint64, []byte, error) {
	if len(pkt) < nonceSize+gcmTagSize+1 {
		return 0, 0, nil, errShortPacket
	}
	nonce := pkt[:nonceSize]
	sessID := binary.BigEndian.Uint32(nonce[0:4])
	if sessID == 0 {
		return 0, 0, nil, errAuthFailed
	}
	counter := binary.BigEndian.Uint64(nonce[4:12])
	plain, err := aead.Open(dst[:0], nonce, pkt[nonceSize:], nonce)
	if err != nil {
		return 0, 0, nil, errAuthFailed
	}
	return sessID, counter, plain, nil
}

// replayWindow implements a 4096-bit sliding anti-replay bitmap (monotonic counters >= 1).
type replayWindow struct {
	mu      sync.Mutex
	maxSeen uint64
	bitmap  [replayWords]uint64
}

func (w *replayWindow) reset() {
	w.mu.Lock()
	w.maxSeen = 0
	clear(w.bitmap[:])
	w.mu.Unlock()
}

func (w *replayWindow) checkAndMark(counter uint64) bool {
	if counter == 0 {
		return false
	}
	w.mu.Lock()
	defer w.mu.Unlock()

	if w.maxSeen == 0 {
		w.maxSeen = counter
		w.bitmap[0] = 1
		return true
	}
	if counter > w.maxSeen {
		shift := counter - w.maxSeen
		if shift >= replayBits {
			clear(w.bitmap[:])
		} else {
			wordShift := int(shift / 64)
			bitShift := uint(shift % 64)
			for i := replayWords - 1; i >= 0; i-- {
				var v uint64
				if i-wordShift >= 0 {
					v = w.bitmap[i-wordShift] << bitShift
					if bitShift != 0 && i-wordShift-1 >= 0 {
						v |= w.bitmap[i-wordShift-1] >> (64 - bitShift)
					}
				}
				w.bitmap[i] = v
			}
		}
		w.maxSeen = counter
		w.bitmap[0] |= 1
		return true
	}

	diff := w.maxSeen - counter
	if diff >= replayBits {
		return false
	}
	word := int(diff / 64)
	bit := uint64(1) << (diff % 64)
	if w.bitmap[word]&bit != 0 {
		return false
	}
	w.bitmap[word] |= bit
	return true
}

// makeCookie computes a stateless 32-byte HMAC-SHA256 cookie bound to (srcIP, clientNonce, serverNonce, 15s bucket).
func (hk *handshakeKeys) makeCookie(ip net.IP, clientNonce, serverNonce []byte, bucket int64) [cookieSize]byte {
	mac := hmac.New(sha256.New, hk.cookieKey[:])
	if ip4 := ip.To4(); ip4 != nil {
		mac.Write(ip4)
	} else {
		mac.Write(ip.To16())
	}
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], uint64(bucket))
	mac.Write(b[:])
	mac.Write(clientNonce)
	mac.Write(serverNonce)
	var out [cookieSize]byte
	copy(out[:], mac.Sum(nil))
	return out
}

func (hk *handshakeKeys) verifyCookie(ip net.IP, clientNonce, serverNonce, cookie []byte, now time.Time) bool {
	if len(cookie) != cookieSize || len(clientNonce) != clientNonceLen || len(serverNonce) != serverNonceLen {
		return false
	}
	b := now.Unix() / 15
	c0 := hk.makeCookie(ip, clientNonce, serverNonce, b)
	if hmac.Equal(c0[:], cookie) {
		return true
	}
	c1 := hk.makeCookie(ip, clientNonce, serverNonce, b-1)
	return hmac.Equal(c1[:], cookie)
}

func buildHandshakeInit(clientNonce, serverNonce, cookie []byte, now time.Time) []byte {
	buf := make([]byte, handshakeInitLen)
	buf[0] = pktHandshakeInit
	binary.BigEndian.PutUint64(buf[2:10], uint64(now.Unix()))
	copy(buf[10:26], clientNonce)
	if len(serverNonce) == serverNonceLen && len(cookie) == cookieSize {
		buf[1] = 1
		copy(buf[26:42], serverNonce)
		copy(buf[42:74], cookie)
	}
	return buf
}

func parseHandshakeInit(plain []byte, now time.Time) (hasCookie bool, clientNonce, serverNonce, cookie []byte, err error) {
	if len(plain) != handshakeInitLen || plain[0] != pktHandshakeInit {
		return false, nil, nil, nil, errShortPacket
	}
	ts := int64(binary.BigEndian.Uint64(plain[2:10]))
	diff := now.Unix() - ts
	if diff < -30 || diff > 30 {
		return false, nil, nil, nil, errBadTimestamp
	}
	hasCookie = plain[1] == 1
	clientNonce = plain[10:26]
	serverNonce = plain[26:42]
	cookie = plain[42:74]
	return hasCookie, clientNonce, serverNonce, cookie, nil
}

func buildHandshakeChallenge(clientNonce, serverNonce []byte, cookie [cookieSize]byte) []byte {
	buf := make([]byte, handshakeChallengeLen)
	buf[0] = pktHandshakeChallenge
	copy(buf[1:17], clientNonce)
	copy(buf[17:33], serverNonce)
	copy(buf[33:65], cookie[:])
	return buf
}

func parseHandshakeChallenge(plain []byte) (clientNonce, serverNonce, cookie []byte, ok bool) {
	if len(plain) != handshakeChallengeLen || plain[0] != pktHandshakeChallenge {
		return nil, nil, nil, false
	}
	return plain[1:17], plain[17:33], plain[33:65], true
}

func buildHandshakeAccept(sessID uint32, clientNonce, serverNonce []byte) []byte {
	buf := make([]byte, handshakeAcceptLen)
	buf[0] = pktHandshakeAccept
	binary.BigEndian.PutUint32(buf[1:5], sessID)
	copy(buf[5:21], clientNonce)
	copy(buf[21:37], serverNonce)
	return buf
}

func parseHandshakeAccept(plain []byte) (sessID uint32, clientNonce, serverNonce []byte, ok bool) {
	if len(plain) != handshakeAcceptLen || plain[0] != pktHandshakeAccept {
		return 0, nil, nil, false
	}
	sessID = binary.BigEndian.Uint32(plain[1:5])
	if sessID == 0 {
		return 0, nil, nil, false
	}
	return sessID, plain[5:21], plain[21:37], true
}

func randomBytes(n int) []byte {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return b
}

func randomUint32() uint32 {
	var b [4]byte
	_, _ = rand.Read(b[:])
	v := binary.BigEndian.Uint32(b[:])
	if v == 0 {
		v = 1
	}
	return v
}

// nonceReplayCache prevents replay of verified HandshakeInit+cookie packets within their validity window.
type nonceReplayCache struct {
	mu      sync.Mutex
	entries map[[clientNonceLen]byte]int64
}

func newNonceReplayCache() *nonceReplayCache {
	return &nonceReplayCache{entries: make(map[[clientNonceLen]byte]int64, 64)}
}

func (c *nonceReplayCache) checkAndAdd(nonce []byte, now time.Time) bool {
	if len(nonce) != clientNonceLen {
		return false
	}
	var key [clientNonceLen]byte
	copy(key[:], nonce)
	nowSec := now.Unix()

	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.entries) > 256 {
		for k, exp := range c.entries {
			if exp < nowSec {
				delete(c.entries, k)
			}
		}
		if len(c.entries) > 4096 {
			clear(c.entries)
		}
	}
	if exp, ok := c.entries[key]; ok && exp >= nowSec {
		return false
	}
	c.entries[key] = nowSec + 45
	return true
}

// ipRateLimiter provides bounded per-IP token buckets (hashed into fixed slots, zero unbounded growth).
type ipRateLimiter struct {
	rate    float64
	burst   float64
	mu      sync.Mutex
	buckets [256]struct {
		tokens   float64
		lastTime time.Time
	}
}

func newIPRateLimiter(rate, burst float64) *ipRateLimiter {
	rl := &ipRateLimiter{rate: rate, burst: burst}
	now := time.Now()
	for i := range rl.buckets {
		rl.buckets[i].tokens = burst
		rl.buckets[i].lastTime = now
	}
	return rl
}

func (rl *ipRateLimiter) allow(ip net.IP) bool {
	if rl == nil {
		return true
	}
	var h uint32 = 2166136261
	raw := ip.To4()
	if raw == nil {
		raw = ip.To16()
	}
	for _, b := range raw {
		h ^= uint32(b)
		h *= 16777619
	}
	idx := h & 0xff

	rl.mu.Lock()
	defer rl.mu.Unlock()
	b := &rl.buckets[idx]
	now := time.Now()
	dt := now.Sub(b.lastTime).Seconds()
	b.lastTime = now
	b.tokens += dt * rl.rate
	if b.tokens > rl.burst {
		b.tokens = rl.burst
	}
	if b.tokens < 1.0 {
		return false
	}
	b.tokens -= 1.0
	return true
}

// rateLimiter is a batch-friendly token bucket (bytes/sec).
type rateLimiter struct {
	mu       sync.Mutex
	rateBps  float64
	burst    float64
	tokens   float64
	lastTime time.Time
}

func newRateLimiter(mbps float64, burstBytes float64) *rateLimiter {
	if mbps <= 0 {
		return nil
	}
	if burstBytes < 128*1024 {
		burstBytes = 128 * 1024
	}
	return &rateLimiter{
		rateBps:  (mbps * 1e6) / 8.0,
		burst:    burstBytes,
		tokens:   burstBytes,
		lastTime: time.Now(),
	}
}

func (rl *rateLimiter) refillAndDebitLocked(n int) {
	now := time.Now()
	dt := now.Sub(rl.lastTime).Seconds()
	rl.lastTime = now
	rl.tokens += dt * rl.rateBps
	if rl.tokens > rl.burst {
		rl.tokens = rl.burst
	}
	rl.tokens -= float64(n)
}

// pace debits n bytes; when block is true it sleeps if deficit >= 250us, otherwise it debits non-blockingly.
func (rl *rateLimiter) pace(n int, block bool) {
	if block {
		rl.wait(n)
	} else {
		rl.debit(n)
	}
}

// debit deducts bytes without blocking (used so unpaced systematic packets count against max-mbps).
func (rl *rateLimiter) debit(n int) {
	if rl == nil {
		return
	}
	rl.mu.Lock()
	rl.refillAndDebitLocked(n)
	// Clamp negative debt so a short burst doesn't stall future repairs for seconds.
	if rl.tokens < -rl.burst {
		rl.tokens = -rl.burst
	}
	rl.mu.Unlock()
}

// wait deducts bytes and sleeps only when deficit exceeds >=250us (avoids micro-sleep timer slack overhead).
func (rl *rateLimiter) wait(n int) {
	if rl == nil {
		return
	}
	rl.mu.Lock()
	rl.refillAndDebitLocked(n)
	var sleep time.Duration
	if rl.tokens < 0 {
		sleep = time.Duration((-rl.tokens / rl.rateBps) * float64(time.Second))
	}
	rl.mu.Unlock()
	if sleep >= 250*time.Microsecond {
		time.Sleep(sleep)
	}
}

type counterGen struct {
	v atomic.Uint64
}

func (g *counterGen) next() uint64 {
	return g.v.Add(1)
}

var wireBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, 2048)
		return &b
	},
}

func getWireBuf() *[]byte {
	return wireBufPool.Get().(*[]byte)
}

func putWireBuf(p *[]byte) {
	if p != nil && cap(*p) >= 2048 {
		*p = (*p)[:2048]
		wireBufPool.Put(p)
	}
}
