package main

import (
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	sessionIdleExpiry  = 120 * time.Second
	flowIdleExpiry     = 60 * time.Second
	maxSessions        = 32
	maxFlowsPerSession = 256
	localSockBufBytes  = 2 * 1024 * 1024
	wanSockBufBytes    = 16 * 1024 * 1024
)

func isTransientReadErr(err error) bool {
	return errors.Is(err, syscall.EINTR) || errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.ENOBUFS)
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

type pendingLocalPkt struct {
	flowID uint16
	data   []byte
}

type upstreamFlow struct {
	conn       *net.UDPConn
	lastActive atomic.Int64 // unix nanos
}

type clientFlow struct {
	addr       *net.UDPAddr
	lastActive int64 // unix nanos
}

type clientFlowMap map[uint16]*clientFlow

func (m clientFlowMap) upsert(flowID uint16, addr *net.UDPAddr, now time.Time) {
	ts := now.UnixNano()
	if cf := m[flowID]; cf != nil {
		cf.addr = addr
		cf.lastActive = ts
		return
	}
	m[flowID] = &clientFlow{addr: addr, lastActive: ts}
}

func (m clientFlowMap) touch(flowID uint16, now time.Time) *net.UDPAddr {
	cf := m[flowID]
	if cf == nil {
		return nil
	}
	cf.lastActive = now.UnixNano()
	return cf.addr
}

func (m clientFlowMap) gc(now time.Time) {
	cutoff := now.Add(-flowIdleExpiry).UnixNano()
	for fid, cf := range m {
		if cf.lastActive < cutoff {
			delete(m, fid)
		}
	}
}

// flowTable manages per-session dialed UDP upstream flows with idle GC and LRU eviction.
type flowTable struct {
	mu      sync.Mutex
	upAddr  *net.UDPAddr
	flows   map[uint16]*upstreamFlow
	stopped atomic.Bool
}

func newFlowTable(upAddr *net.UDPAddr) *flowTable {
	return &flowTable{
		upAddr: upAddr,
		flows:  make(map[uint16]*upstreamFlow),
	}
}

func (ft *flowTable) close() bool {
	if !ft.stopped.CompareAndSwap(false, true) {
		return false
	}
	ft.mu.Lock()
	for fid, f := range ft.flows {
		_ = f.conn.Close()
		delete(ft.flows, fid)
	}
	ft.mu.Unlock()
	return true
}

func (ft *flowTable) gc(now time.Time) {
	cutoff := now.Add(-flowIdleExpiry).UnixNano()
	ft.mu.Lock()
	for fid, f := range ft.flows {
		if f.lastActive.Load() < cutoff {
			_ = f.conn.Close()
			delete(ft.flows, fid)
		}
	}
	ft.mu.Unlock()
}

func (ft *flowTable) evictOldestLocked() {
	var oldestID uint16
	var oldestTS int64
	first := true
	for fid, f := range ft.flows {
		ts := f.lastActive.Load()
		if first || ts < oldestTS {
			oldestTS = ts
			oldestID = fid
			first = false
		}
	}
	if !first {
		_ = ft.flows[oldestID].conn.Close()
		delete(ft.flows, oldestID)
	}
}

func (ft *flowTable) getOrDial(flowID uint16, now time.Time, onResp func(flowID uint16, data []byte)) *upstreamFlow {
	ft.mu.Lock()
	if ft.stopped.Load() {
		ft.mu.Unlock()
		return nil
	}
	if f, ok := ft.flows[flowID]; ok {
		f.lastActive.Store(now.UnixNano())
		ft.mu.Unlock()
		return f
	}
	if len(ft.flows) >= maxFlowsPerSession {
		ft.evictOldestLocked()
	}
	uc, err := net.DialUDP("udp", nil, ft.upAddr)
	if err != nil {
		ft.mu.Unlock()
		return nil
	}
	_ = uc.SetReadBuffer(localSockBufBytes)
	_ = uc.SetWriteBuffer(localSockBufBytes)
	f := &upstreamFlow{conn: uc}
	f.lastActive.Store(now.UnixNano())
	ft.flows[flowID] = f
	ft.mu.Unlock()

	go func(fid uint16, fl *upstreamFlow) {
		defer func() {
			ft.mu.Lock()
			if ft.flows[fid] == fl {
				delete(ft.flows, fid)
			}
			ft.mu.Unlock()
			_ = fl.conn.Close()
		}()
		rbuf := make([]byte, 2048)
		for {
			rn, rerr := fl.conn.Read(rbuf)
			if rerr != nil {
				if ft.stopped.Load() || errors.Is(rerr, net.ErrClosed) {
					return
				}
				if errors.Is(rerr, syscall.ECONNREFUSED) {
					// Transient upstream restart (e.g. sing-box reload): back off briefly instead of leaking.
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

type serverSession interface {
	comparable
	close()
	gcFlows(now time.Time)
	lastActiveTime() time.Time
}

type sessionTable[S serverSession] struct {
	mu       sync.Mutex
	sessions map[uint32]S
}

func newSessionTable[S serverSession]() *sessionTable[S] {
	return &sessionTable[S]{sessions: make(map[uint32]S)}
}

func (st *sessionTable[S]) get(id uint32) (S, bool) {
	st.mu.Lock()
	s, ok := st.sessions[id]
	st.mu.Unlock()
	return s, ok
}

func (st *sessionTable[S]) insertWithEviction(makeSession func(sid uint32) (S, error)) (uint32, S, error) {
	var zero S
	var evicted S
	var hasEvicted bool

	st.mu.Lock()
	var sid uint32
	for {
		sid = randomUint32()
		if _, exists := st.sessions[sid]; !exists {
			break
		}
	}
	s, err := makeSession(sid)
	if err != nil {
		st.mu.Unlock()
		return 0, zero, err
	}
	if len(st.sessions) >= maxSessions {
		var oldestID uint32
		var oldestTime time.Time
		first := true
		for id, cur := range st.sessions {
			la := cur.lastActiveTime()
			if first || la.Before(oldestTime) {
				oldestTime = la
				oldestID = id
				first = false
			}
		}
		if !first {
			evicted = st.sessions[oldestID]
			hasEvicted = true
			delete(st.sessions, oldestID)
		}
	}
	st.sessions[sid] = s
	st.mu.Unlock()
	if hasEvicted {
		evicted.close()
	}
	return sid, s, nil
}

func (st *sessionTable[S]) closeAll() {
	var toClose []S
	st.mu.Lock()
	for id, s := range st.sessions {
		delete(st.sessions, id)
		toClose = append(toClose, s)
	}
	st.mu.Unlock()
	for _, s := range toClose {
		s.close()
	}
}

func (st *sessionTable[S]) startGC(stopCh <-chan struct{}, onStop func()) func() {
	gcStop := make(chan struct{})
	go func() {
		tk := time.NewTicker(15 * time.Second)
		defer tk.Stop()
		for {
			select {
			case <-gcStop:
				return
			case <-stopCh:
				if onStop != nil {
					onStop()
				}
				return
			case <-tk.C:
				now := time.Now()
				var expired []S
				st.mu.Lock()
				for id, s := range st.sessions {
					if now.Sub(s.lastActiveTime()) > sessionIdleExpiry {
						delete(st.sessions, id)
						expired = append(expired, s)
					} else {
						s.gcFlows(now)
					}
				}
				st.mu.Unlock()
				for _, s := range expired {
					s.close()
				}
			}
		}
	}()
	return func() {
		close(gcStop)
		st.closeAll()
	}
}

// verifyServerHandshake validates an incoming handshake packet, issuing a cookie challenge
// if needed and enforcing anti-replay on the server-minted serverNonce.
// Returns (clientNonce, serverNonce, accepted, authFailed).
func verifyServerHandshake(
	hk *handshakeKeys,
	hsRL *ipRateLimiter,
	nonceCache *nonceReplayCache,
	peerIP net.IP,
	raw []byte,
	plainBuf []byte,
	now time.Time,
	sendChallenge func(challengePlain []byte),
) (clientNonce, serverNonce []byte, accepted bool, authFailed bool) {
	if !hsRL.allow(peerIP) {
		return nil, nil, false, false
	}
	plain, err := openHandshake(hk.hsC2S, plainBuf, raw)
	if err != nil {
		return nil, nil, false, true
	}
	hasCookie, cNonce, sNonce, cookie, err := parseHandshakeInit(plain, now)
	if err != nil {
		return nil, nil, false, false
	}
	if !hasCookie {
		sNonce = randomBytes(serverNonceLen)
		c := hk.makeCookie(peerIP, cNonce, sNonce, now.Unix()/15)
		sendChallenge(buildHandshakeChallenge(cNonce, sNonce, c))
		return nil, nil, false, false
	}
	if !hk.verifyCookie(peerIP, cNonce, sNonce, cookie, now) {
		return nil, nil, false, false
	}
	if !nonceCache.checkAndAdd(sNonce, now) {
		return nil, nil, false, false
	}
	return cNonce, sNonce, true, false
}
