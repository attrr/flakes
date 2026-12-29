package main

import (
	"crypto/subtle"
	"encoding/binary"
	"math"
	"math/bits"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// 1360B max inner UDP datagram + 2B flowID keeps worst-case outer packet <= 1455B (no PPPoE 1492 fragmentation).
	maxInnerDatagram = 1360
	flowHeaderLen    = 2
	maxInnerUDP      = flowHeaderLen + maxInnerDatagram
	shardBufLen      = 2 + maxInnerUDP
	maxFECRetain     = 256
	maxFECK          = 64
	// Systematic plaintext: [type(1)][gid(4)][idx(1)][prevK(1)][origLen(2)][payload]
	sysPlainHdr = 1 + 4 + 1 + 1 + 2
	// Repair plaintext:     [type(1)][gid(4)][actualK(1)][mask(8)][maxLen(2)][xoredShard(2+maxLen)]
	repPlainHdr = 1 + 4 + 1 + 8 + 2
	// Feedback plaintext:   [type(1)][lossPPM(4)][unrecov(2)]
	fecFeedbackLen = 1 + 4 + 2

	fecFeedbackInterval   = 500 * time.Millisecond
	fecFeedbackMinSamples = 20
	fecFeedbackStaleAfter = 3 * time.Second
)

type fecConfig struct {
	K            int
	R            int
	MinR         int
	Adaptive     bool
	AdaptiveMinR int
	Flush        time.Duration
	Reorder      time.Duration
	MaxMbps      float64
}

func buildFECFeedback(lossPPM uint32, unrecov uint16) []byte {
	b := make([]byte, fecFeedbackLen)
	b[0] = pktFECFeedback
	binary.BigEndian.PutUint32(b[1:5], lossPPM)
	binary.BigEndian.PutUint16(b[5:7], unrecov)
	return b
}

func parseFECFeedback(plain []byte) (lossPPM uint32, unrecov uint16, ok bool) {
	if len(plain) != fecFeedbackLen || plain[0] != pktFECFeedback {
		return 0, 0, false
	}
	return binary.BigEndian.Uint32(plain[1:5]), binary.BigEndian.Uint16(plain[5:7]), true
}

// computeAdaptiveR sizes full-group repairs R so that Binomial(K+R, 1-p) delivers >= K+overhead
// symbols with a 2.5-sigma tail margin, clamped to [minR, maxR].
func computeAdaptiveR(k int, p float64, minR, maxR int) int {
	if maxR <= 0 || k <= 0 {
		return 0
	}
	if minR < 0 {
		minR = 0
	}
	if minR > maxR {
		minR = maxR
	}
	if p <= 0 {
		return minR
	}
	if p >= 0.90 {
		return maxR
	}
	overhead := 2.0
	if k < 4 {
		overhead = 1.0
	}
	target := float64(k) + overhead
	q := 1.0 - p
	z := 2.5
	b := z * math.Sqrt(p*q)
	x := (b + math.Sqrt(b*b+4.0*q*target)) / (2.0 * q)
	n := int(math.Ceil(x * x))
	r := n - k
	if r < minR {
		return minR
	}
	if r > maxR {
		return maxR
	}
	return r
}

// fecLossTracker measures exact outer wire packet loss from monotonic session counters
// plus undecodable FEC group counts, emitting feedback only while traffic is active.
type fecLossTracker struct {
	mu          sync.Mutex
	init        bool
	baseCounter uint64
	maxCounter  uint64
	rxCount     uint64
	unrecov     uint32
	lastSent    time.Time
}

func (lt *fecLossTracker) reset() {
	lt.mu.Lock()
	lt.init = false
	lt.baseCounter = 0
	lt.maxCounter = 0
	lt.rxCount = 0
	lt.unrecov = 0
	lt.lastSent = time.Time{}
	lt.mu.Unlock()
}

func (lt *fecLossTracker) recordUnrecov() {
	lt.mu.Lock()
	lt.unrecov++
	lt.mu.Unlock()
}

func (lt *fecLossTracker) recordRx(counter uint64, now time.Time) (send bool, lossPPM uint32, unrecov uint16) {
	lt.mu.Lock()
	defer lt.mu.Unlock()
	if !lt.init {
		lt.init = true
		lt.baseCounter = counter
		lt.maxCounter = counter
		lt.rxCount = 0
		lt.lastSent = now
		return false, 0, 0
	}
	if counter > lt.maxCounter {
		lt.maxCounter = counter
	}
	if counter > lt.baseCounter {
		lt.rxCount++
	}
	if now.Sub(lt.lastSent) < fecFeedbackInterval {
		return false, 0, 0
	}
	expected := lt.maxCounter - lt.baseCounter
	if expected < fecFeedbackMinSamples && (lt.unrecov == 0 || expected == 0) {
		return false, 0, 0
	}
	rx := lt.rxCount
	if rx > expected {
		rx = expected
	}
	lost := expected - rx
	ppm := uint32((lost * 1_000_000) / expected)
	u := lt.unrecov
	if u > 0xffff {
		u = 0xffff
	}
	lt.baseCounter = lt.maxCounter
	lt.rxCount = 0
	lt.unrecov = 0
	lt.lastSent = now
	return true, ppm, uint16(u)
}

var shardPool = sync.Pool{
	New: func() any {
		b := make([]byte, shardBufLen)
		return &b
	},
}

func getShardBuf(n int) *[]byte {
	p := shardPool.Get().(*[]byte)
	b := (*p)[:n]
	clear(b)
	return p
}

func putShardBuf(p *[]byte) {
	if p != nil && cap(*p) >= shardBufLen {
		*p = (*p)[:shardBufLen]
		shardPool.Put(p)
	}
}

func xorBytes(dst, src []byte, n int) {
	if n <= 0 {
		return
	}
	subtle.XORBytes(dst[:n], dst[:n], src[:n])
}

// RFC 1982 signed modular comparison for uint32 group IDs (0 is reserved/skipped on wrap).
func gidLess(a, b uint32) bool {
	return int32(a-b) < 0
}

func nextGIDNum(g uint32) uint32 {
	g++
	if g == 0 {
		g = 1
	}
	return g
}

func maskAllBits(k int) uint64 {
	if k >= 64 {
		return ^uint64(0)
	}
	return (uint64(1) << k) - 1
}

type xorShift64 uint64

func (x *xorShift64) next() uint64 {
	v := *x
	if v == 0 {
		v = 0x9e3779b97f4a7c15
	}
	v ^= v << 13
	v ^= v >> 7
	v ^= v << 17
	*x = v
	return uint64(v)
}

type fecClosedGroup struct {
	gid     uint32
	actualK int
	maxLen  int
	shards  []*[]byte
	lengths []int
}

// fecSender emits systematic packets immediately (0ms delay) and encodes/emits GF(2) repair packets
// asynchronously in a dedicated worker goroutine so incoming reads never stall on repair XOR or pacing.
type fecSender struct {
	cfg     fecConfig
	mu      sync.Mutex
	gid     uint32
	prevK   uint8
	shards  []*[]byte
	lengths []int
	maxLen  int
	opened  time.Time
	emitFn  func(plain []byte, isRepair bool)

	repCh   chan fecClosedGroup
	stopCh  chan struct{}
	wg      sync.WaitGroup
	stopped atomic.Bool

	effR         atomic.Int64
	adaptMu      sync.Mutex
	lossEst      float64
	lastFeedback time.Time
}

func newFECSender(cfg fecConfig, seed uint64, emitFn func(plain []byte, isRepair bool)) *fecSender {
	if cfg.K <= 0 || cfg.K > maxFECK {
		cfg.K = 32
	}
	if cfg.Flush <= 0 {
		cfg.Flush = 4 * time.Millisecond
	}
	if cfg.AdaptiveMinR < 0 {
		cfg.AdaptiveMinR = 0
	}
	if cfg.AdaptiveMinR > cfg.R {
		cfg.AdaptiveMinR = cfg.R
	}
	s := &fecSender{
		cfg:     cfg,
		gid:     1,
		shards:  make([]*[]byte, 0, cfg.K),
		lengths: make([]int, 0, cfg.K),
		emitFn:  emitFn,
		repCh:   make(chan fecClosedGroup, 16),
		stopCh:  make(chan struct{}),
		lossEst: -1,
	}
	s.effR.Store(int64(cfg.R))
	s.wg.Add(2)
	go s.repairWorker(xorShift64(seed))
	go s.flushLoop()
	return s
}

func (s *fecSender) effectiveR() int {
	return int(s.effR.Load())
}

func (s *fecSender) onFeedback(lossPPM uint32, unrecov uint16, now time.Time) {
	if !s.cfg.Adaptive || s.cfg.R <= 0 {
		return
	}
	p := float64(lossPPM) / 1e6
	if p < 0 {
		p = 0
	}
	if p > 0.95 {
		p = 0.95
	}
	if unrecov > 0 {
		p += 0.05
		if p > 0.95 {
			p = 0.95
		}
	}
	s.adaptMu.Lock()
	if s.lossEst < 0 {
		s.lossEst = p
	} else if p > s.lossEst {
		s.lossEst = 0.7*p + 0.3*s.lossEst
	} else {
		s.lossEst = 0.15*p + 0.85*s.lossEst
	}
	s.lastFeedback = now
	newR := computeAdaptiveR(s.cfg.K, s.lossEst, s.cfg.AdaptiveMinR, s.cfg.R)
	s.adaptMu.Unlock()
	s.effR.Store(int64(newR))
}

func (s *fecSender) maybeRevertStaleFeedback(now time.Time) {
	if !s.cfg.Adaptive || s.cfg.R <= 0 || int(s.effR.Load()) >= s.cfg.R {
		return
	}
	s.adaptMu.Lock()
	defer s.adaptMu.Unlock()
	if s.lastFeedback.IsZero() || now.Sub(s.lastFeedback) < fecFeedbackStaleAfter {
		return
	}
	cur := int(s.effR.Load())
	next := cur + (s.cfg.R-cur+1)/2
	if next > s.cfg.R {
		next = s.cfg.R
	}
	s.lastFeedback = now
	s.effR.Store(int64(next))
}

func (s *fecSender) close() {
	if s.stopped.CompareAndSwap(false, true) {
		close(s.stopCh)
		s.wg.Wait()
		s.mu.Lock()
		for _, sp := range s.shards {
			putShardBuf(sp)
		}
		s.shards = nil
		s.lengths = nil
		s.mu.Unlock()
	}
}

func (s *fecSender) flushLoop() {
	defer s.wg.Done()
	iv := s.cfg.Flush / 2
	if iv < time.Millisecond {
		iv = time.Millisecond
	}
	tk := time.NewTicker(iv)
	defer tk.Stop()
	for {
		select {
		case <-s.stopCh:
			return
		case <-tk.C:
			s.mu.Lock()
			var closed *fecClosedGroup
			if len(s.shards) > 0 && time.Since(s.opened) >= s.cfg.Flush {
				cg := s.takeGroupLocked()
				closed = &cg
			}
			s.mu.Unlock()
			if closed != nil {
				s.enqueueRepairs(*closed)
			}
		}
	}
}

func (s *fecSender) enqueueRepairs(cg fecClosedGroup) {
	select {
	case s.repCh <- cg:
	case <-s.stopCh:
		releaseClosedGroup(cg)
	default:
		// Repair queue full (extreme congestion): drop stale repair batch rather than stalling systematic reads.
		releaseClosedGroup(cg)
	}
}

func releaseClosedGroup(cg fecClosedGroup) {
	for _, sp := range cg.shards {
		putShardBuf(sp)
	}
}

func (s *fecSender) repairWorker(rng xorShift64) {
	defer s.wg.Done()
	repBuf := make([]byte, repPlainHdr+shardBufLen)
	for {
		select {
		case <-s.stopCh:
			for {
				select {
				case cg := <-s.repCh:
					releaseClosedGroup(cg)
				default:
					return
				}
			}
		case cg := <-s.repCh:
			s.emitGroupRepairs(cg, &rng, repBuf)
			releaseClosedGroup(cg)
		}
	}
}

func (s *fecSender) emitGroupRepairs(cg fecClosedGroup, rng *xorShift64, repBuf []byte) {
	actualK := cg.actualK
	if actualK <= 0 {
		return
	}
	s.maybeRevertStaleFeedback(time.Now())
	curR := int(s.effR.Load())
	rCount := int(math.Ceil(float64(curR) * float64(actualK) / float64(s.cfg.K)))
	effMinR := s.cfg.MinR
	if s.cfg.Adaptive && s.cfg.R > 0 && curR < s.cfg.R {
		effMinR = int(math.Ceil(float64(s.cfg.MinR) * float64(curR) / float64(s.cfg.R)))
		floorMinR := s.cfg.MinR
		if floorMinR > 2 {
			floorMinR = 2
		}
		if effMinR < floorMinR {
			effMinR = floorMinR
		}
	}
	if rCount < effMinR {
		rCount = effMinR
	}
	if rCount <= 0 {
		return
	}

	mAll := maskAllBits(actualK)
	shardSize := 2 + cg.maxLen
	pktLen := repPlainHdr + shardSize

	for r := 0; r < rCount; r++ {
		if s.stopped.Load() {
			return
		}
		var mask uint64
		if actualK == 1 {
			mask = 1
		} else {
			mask = rng.next() & mAll
			if mask == 0 {
				mask = uint64(1) << (r % actualK)
			}
		}
		pkt := repBuf[:pktLen]
		pkt[0] = pktFECRepair
		binary.BigEndian.PutUint32(pkt[1:5], cg.gid)
		pkt[5] = byte(actualK)
		binary.BigEndian.PutUint64(pkt[6:14], mask)
		binary.BigEndian.PutUint16(pkt[14:16], uint16(cg.maxLen))
		body := pkt[repPlainHdr:]
		clear(body)
		m := mask
		for m != 0 {
			i := bits.TrailingZeros64(m)
			xorBytes(body, (*cg.shards[i])[:cg.lengths[i]], cg.lengths[i])
			m &= m - 1
		}
		s.emitFn(pkt, true)
	}
}

func (s *fecSender) takeGroupLocked() fecClosedGroup {
	cg := fecClosedGroup{
		gid:     s.gid,
		actualK: len(s.shards),
		maxLen:  s.maxLen,
		shards:  s.shards,
		lengths: s.lengths,
	}
	s.prevK = uint8(cg.actualK)
	s.gid = nextGIDNum(s.gid)
	s.shards = make([]*[]byte, 0, s.cfg.K)
	s.lengths = make([]int, 0, s.cfg.K)
	s.maxLen = 0
	return cg
}

func (s *fecSender) push(payload []byte) {
	if len(payload) == 0 || len(payload) > maxInnerUDP || s.stopped.Load() {
		return
	}

	s.mu.Lock()
	if s.stopped.Load() {
		s.mu.Unlock()
		return
	}
	if len(s.shards) == 0 {
		s.opened = time.Now()
		s.maxLen = 0
	}
	idx := len(s.shards)
	gid := s.gid
	prevK := s.prevK

	shLen := 2 + len(payload)
	sp := getShardBuf(shLen)
	sh := (*sp)[:shLen]
	binary.BigEndian.PutUint16(sh[0:2], uint16(len(payload)))
	copy(sh[2:], payload)
	s.shards = append(s.shards, sp)
	s.lengths = append(s.lengths, shLen)
	if len(payload) > s.maxLen {
		s.maxLen = len(payload)
	}

	var closed *fecClosedGroup
	if len(s.shards) >= s.cfg.K {
		cg := s.takeGroupLocked()
		closed = &cg
	}
	s.mu.Unlock()

	// Emit systematic packet immediately using pooled buffer (0ms delay, zero blocking on repairs).
	wp := getWireBuf()
	sys := (*wp)[:sysPlainHdr+len(payload)]
	sys[0] = pktFECSystematic
	binary.BigEndian.PutUint32(sys[1:5], gid)
	sys[5] = byte(idx)
	sys[6] = prevK
	binary.BigEndian.PutUint16(sys[7:9], uint16(len(payload)))
	copy(sys[9:], payload)
	s.emitFn(sys, false)
	putWireBuf(wp)

	if closed != nil {
		s.enqueueRepairs(*closed)
	}
}

type fecGroupDec struct {
	gid       uint32
	actualK   int
	maxLen    int
	rank      int
	rowsC     [maxFECK]uint64
	rowsD     [maxFECK]*[]byte
	pivot     uint64
	ready     [maxFECK][]byte
	emitted   uint64
	decoded   bool
	finalized bool
}

func (g *fecGroupDec) releaseRows() {
	for i := 0; i < maxFECK; i++ {
		if g.rowsD[i] != nil {
			putShardBuf(g.rowsD[i])
			g.rowsD[i] = nil
		}
	}
}

func (g *fecGroupDec) fullPivot() bool {
	return g.actualK > 0 && (g.pivot&maskAllBits(g.actualK)) == maskAllBits(g.actualK)
}

func (g *fecGroupDec) addRow(mask uint64, data []byte) {
	if g.decoded || mask == 0 {
		return
	}
	rowLen := 2 + g.maxLen
	if len(data) > rowLen {
		rowLen = len(data)
	}
	if rowLen > shardBufLen {
		rowLen = shardBufLen
	}

	vp := getShardBuf(shardBufLen)
	v := (*vp)[:shardBufLen]
	copy(v, data)

	inserted := false
	for mask != 0 {
		i := bits.TrailingZeros64(mask)
		bit := uint64(1) << i
		if g.pivot&bit != 0 {
			mask ^= g.rowsC[i]
			xorBytes(v, (*g.rowsD[i])[:rowLen], rowLen)
		} else {
			g.rowsC[i] = mask
			g.rowsD[i] = vp
			g.pivot |= bit
			g.rank++
			inserted = true
			if mask&(mask-1) == 0 && g.ready[i] == nil {
				if p := extractShardPayload(v); p != nil {
					g.ready[i] = p
				}
			}
			break
		}
	}
	if !inserted {
		putShardBuf(vp)
	}
	if g.fullPivot() {
		g.backSub()
	}
}

func (g *fecGroupDec) backSub() {
	rowLen := 2 + g.maxLen
	if rowLen > shardBufLen {
		rowLen = shardBufLen
	}
	for i := g.actualK - 1; i >= 0; i-- {
		if g.rowsD[i] == nil {
			continue
		}
		di := (*g.rowsD[i])[:rowLen]
		// Bit-scan only set upper bits instead of looping over all j.
		rem := g.rowsC[i] &^ (uint64(1) << i)
		for rem != 0 {
			j := bits.TrailingZeros64(rem)
			if j < g.actualK && g.rowsD[j] != nil {
				xorBytes(di, (*g.rowsD[j])[:rowLen], rowLen)
				g.rowsC[i] ^= g.rowsC[j]
			}
			rem &= rem - 1
		}
	}
	for i := 0; i < g.actualK; i++ {
		if g.ready[i] == nil && g.rowsD[i] != nil {
			if p := extractShardPayload((*g.rowsD[i])[:rowLen]); p != nil {
				g.ready[i] = p
			}
		}
	}
	g.decoded = true
	g.releaseRows()
}

func extractShardPayload(row []byte) []byte {
	if len(row) < 2 {
		return nil
	}
	origLen := int(binary.BigEndian.Uint16(row[0:2]))
	if origLen == 0 || origLen > maxInnerUDP || 2+origLen > len(row) {
		return nil
	}
	out := make([]byte, origLen)
	copy(out, row[2:2+origLen])
	return out
}

// fecReceiver decodes GF(2) groups and delivers payloads in strictly serialized ascending (gid, idx) order
// when reorder > 0, preventing QUIC's kPacketThreshold=3 spurious retransmissions.
type fecReceiver struct {
	reorder   time.Duration
	deliverFn func(payload []byte)
	onUnrecov func()

	deliverMu    sync.Mutex // Always acquired BEFORE r.mu so deliverFn runs strictly in-order.
	mu           sync.Mutex
	groups       map[uint32]*fecGroupDec
	maxGID       uint32
	initNext     bool
	nextGID      uint32
	nextIdx      int
	blockedSince time.Time

	stopCh  chan struct{}
	wg      sync.WaitGroup
	stopped atomic.Bool
}

func newFECReceiver(reorder time.Duration, deliverFn func(payload []byte)) *fecReceiver {
	r := &fecReceiver{
		reorder:   reorder,
		deliverFn: deliverFn,
		groups:    make(map[uint32]*fecGroupDec, 64),
		stopCh:    make(chan struct{}),
	}
	if reorder > 0 {
		r.wg.Add(1)
		go r.drainLoop()
	}
	return r
}

func (r *fecReceiver) close() {
	if r.stopped.CompareAndSwap(false, true) {
		close(r.stopCh)
		r.wg.Wait()
		r.mu.Lock()
		for gid, g := range r.groups {
			g.releaseRows()
			delete(r.groups, gid)
		}
		r.mu.Unlock()
	}
}

func (r *fecReceiver) drainLoop() {
	defer r.wg.Done()
	tk := time.NewTicker(2 * time.Millisecond)
	defer tk.Stop()
	for {
		select {
		case <-r.stopCh:
			return
		case <-tk.C:
			r.deliverMu.Lock()
			r.mu.Lock()
			out := r.drainOrderedLocked(time.Now())
			r.mu.Unlock()
			for _, p := range out {
				r.deliverFn(p)
			}
			r.deliverMu.Unlock()
		}
	}
}

func (r *fecReceiver) onPacket(plain []byte) {
	if len(plain) < 2 || r.stopped.Load() {
		return
	}
	now := time.Now()
	r.deliverMu.Lock()
	r.mu.Lock()
	if r.stopped.Load() {
		r.mu.Unlock()
		r.deliverMu.Unlock()
		return
	}

	var out [][]byte
	advancedMax := false

	switch plain[0] {
	case pktFECSystematic:
		if len(plain) < sysPlainHdr {
			break
		}
		gid := binary.BigEndian.Uint32(plain[1:5])
		idx := int(plain[5])
		prevK := int(plain[6])
		origLen := int(binary.BigEndian.Uint16(plain[7:9]))
		if gid == 0 || idx >= maxFECK || origLen == 0 || origLen > maxInnerUDP || len(plain) != sysPlainHdr+origLen {
			break
		}
		if r.initNext && gidLess(gid, r.nextGID) {
			break
		}

		// Propagate previous group's exact actualK so drainOrderedLocked never stalls waiting for a repair packet!
		if prevK > 0 && prevK <= maxFECK {
			prevGID := gid - 1
			if prevGID == 0 {
				prevGID = ^uint32(0)
			}
			if pg := r.groups[prevGID]; pg != nil && pg.actualK == 0 {
				pg.actualK = prevK
				if pg.fullPivot() && !pg.decoded {
					pg.backSub()
				}
			}
		}

		g, isNewMax := r.getOrCreateLocked(gid)
		advancedMax = isNewMax
		if g.finalized || (g.actualK > 0 && idx >= g.actualK) {
			break
		}
		if origLen > g.maxLen {
			g.maxLen = origLen
		}
		if g.ready[idx] == nil {
			p := make([]byte, origLen)
			copy(p, plain[sysPlainHdr:])
			g.ready[idx] = p
		}
		if g.pivot&(uint64(1)<<idx) == 0 && !g.decoded {
			sp := getShardBuf(2 + origLen)
			row := (*sp)[:2+origLen]
			binary.BigEndian.PutUint16(row[0:2], uint16(origLen))
			copy(row[2:], plain[sysPlainHdr:])
			g.addRow(uint64(1)<<idx, row)
			putShardBuf(sp)
		}
		if r.reorder <= 0 {
			out = r.collectUnorderedLocked(g)
		} else {
			out = r.drainOrderedLocked(now)
		}

	case pktFECRepair:
		if len(plain) < repPlainHdr {
			break
		}
		gid := binary.BigEndian.Uint32(plain[1:5])
		actualK := int(plain[5])
		mask := binary.BigEndian.Uint64(plain[6:14])
		maxLen := int(binary.BigEndian.Uint16(plain[14:16]))
		if gid == 0 || actualK <= 0 || actualK > maxFECK || maxLen == 0 || maxLen > maxInnerUDP || len(plain) != repPlainHdr+2+maxLen {
			break
		}
		// Reject any out-of-range mask bits >= actualK to prevent backSub inconsistency/panic.
		if mask == 0 || (mask&^maskAllBits(actualK)) != 0 {
			break
		}
		if r.initNext && gidLess(gid, r.nextGID) {
			break
		}
		g, isNewMax := r.getOrCreateLocked(gid)
		advancedMax = isNewMax
		if g.finalized {
			break
		}
		if g.actualK == 0 {
			g.actualK = actualK
		} else if g.actualK != actualK {
			break
		}
		if maxLen > g.maxLen {
			g.maxLen = maxLen
		}
		// Short-circuit if all systematic packets of this group are already received/decoded.
		if !g.decoded {
			if g.fullPivot() {
				g.backSub()
			} else {
				g.addRow(mask, plain[repPlainHdr:])
			}
		}
		if r.reorder <= 0 {
			out = r.collectUnorderedLocked(g)
		} else {
			out = r.drainOrderedLocked(now)
		}
	}

	if advancedMax {
		r.evictOldLocked()
	}
	r.mu.Unlock()

	for _, p := range out {
		r.deliverFn(p)
	}
	r.deliverMu.Unlock()
}

func (r *fecReceiver) getOrCreateLocked(gid uint32) (*fecGroupDec, bool) {
	isNewMax := false
	if !r.initNext {
		r.initNext = true
		r.nextGID = gid
		r.nextIdx = 0
		r.maxGID = gid
		isNewMax = true
	} else if gidLess(r.maxGID, gid) {
		r.maxGID = gid
		isNewMax = true
	}
	g, ok := r.groups[gid]
	if !ok {
		g = &fecGroupDec{gid: gid}
		r.groups[gid] = g
	}
	return g, isNewMax
}

func (r *fecReceiver) collectUnorderedLocked(g *fecGroupDec) [][]byte {
	var out [][]byte
	limit := maxFECK
	if g.actualK > 0 {
		limit = g.actualK
	}
	for i := 0; i < limit; i++ {
		bit := uint64(1) << i
		if g.ready[i] != nil && g.emitted&bit == 0 {
			g.emitted |= bit
			out = append(out, g.ready[i])
			g.ready[i] = nil
		}
	}
	if g.decoded && !g.finalized {
		g.finalized = true
		g.releaseRows()
	}
	return out
}

func (r *fecReceiver) drainOrderedLocked(now time.Time) [][]byte {
	if !r.initNext {
		return nil
	}
	var out [][]byte
	for !gidLess(r.maxGID, r.nextGID) {
		g := r.groups[r.nextGID]
		if g != nil {
			for r.nextIdx < maxFECK && g.ready[r.nextIdx] != nil {
				bit := uint64(1) << r.nextIdx
				if g.emitted&bit == 0 {
					g.emitted |= bit
					out = append(out, g.ready[r.nextIdx])
					g.ready[r.nextIdx] = nil
				}
				r.nextIdx++
				r.blockedSince = time.Time{}
			}
			if g.actualK > 0 && r.nextIdx >= g.actualK {
				g.finalized = true
				g.releaseRows()
				delete(r.groups, r.nextGID)
				r.nextGID = nextGIDNum(r.nextGID)
				r.nextIdx = 0
				r.blockedSince = time.Time{}
				continue
			}
		}

		hasLater := gidLess(r.nextGID, r.maxGID)
		if !hasLater && g != nil {
			for i := r.nextIdx + 1; i < maxFECK; i++ {
				if g.ready[i] != nil {
					hasLater = true
					break
				}
			}
		}
		if !hasLater {
			r.blockedSince = time.Time{}
			break
		}

		if r.blockedSince.IsZero() {
			r.blockedSince = now
			break
		}
		if now.Sub(r.blockedSince) < r.reorder {
			break
		}

		if g != nil {
			limit := maxFECK
			if g.actualK > 0 {
				limit = g.actualK
			}
			missed := false
			for i := r.nextIdx; i < limit; i++ {
				bit := uint64(1) << i
				if g.ready[i] != nil && g.emitted&bit == 0 {
					g.emitted |= bit
					out = append(out, g.ready[i])
					g.ready[i] = nil
				} else if g.emitted&bit == 0 {
					missed = true
				}
			}
			if missed && r.onUnrecov != nil {
				r.onUnrecov()
			}
			g.finalized = true
			g.releaseRows()
			delete(r.groups, r.nextGID)
		} else if r.onUnrecov != nil {
			r.onUnrecov()
		}
		r.nextGID = nextGIDNum(r.nextGID)
		r.nextIdx = 0
		r.blockedSince = time.Time{}
	}
	return out
}

func (r *fecReceiver) evictOldLocked() {
	if !r.initNext {
		return
	}
	for gid, g := range r.groups {
		if int32(r.maxGID-gid) > maxFECRetain {
			g.releaseRows()
			delete(r.groups, gid)
		}
	}
	if int32(r.maxGID-r.nextGID) > maxFECRetain {
		r.nextGID = r.maxGID - maxFECRetain
		if r.nextGID == 0 {
			r.nextGID = 1
		}
		r.nextIdx = 0
		r.blockedSince = time.Time{}
	}
}
