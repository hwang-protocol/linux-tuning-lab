package main

// 竞价服务（DSP Bidder）。
//   POST /openrtb2/bid   竞价请求 → 出价（200 + BidResponse）或不出价（204）
//   GET  /win            ADX 的赢标通知（nurl）：扣预算、记频次
//   GET  /imp            曝光像素（素材里的 1x1 图片）
//   GET  /click          点击跳转：记录后 302 到落地页
//   GET  /stats          各项计数，压测程序用来算每请求 CPU、各阶段耗时
//   POST /admin/reset    清空预算消耗和频次
//   GET  /admin/state    查某个广告计划的花费和某个用户的频次

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"hash/fnv"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

// 不出价的原因
const (
	rBlockedPub = iota
	rCoppa
	rBadImp
	rUnsupportedSize
	rNoCandidates
	rAllFiltered
	rBelowFloor
	rShed
	rLate
	rGone
	nReasons
)

var reasonName = [nReasons]string{"blocked_publisher", "coppa", "bad_imp", "unsupported_size", "no_candidates", "all_filtered", "below_floor", "shed", "late", "client_gone"}

// OpenRTB 的不出价原因码（nbr）。没有对应的用 0（未知）
var reasonNBR = [nReasons]int{7, 0, 2, 2, 0, 0, 0, 1, 1, 1}

const (
	sParse = iota
	sReqFilter
	sProfile
	sRetrieve
	sAdFilter
	sCoarse
	sFine
	sRespond
	nStages
)

var stageName = [nStages]string{"parse", "req_filter", "profile", "retrieve", "ad_filter", "coarse", "fine", "respond"}

type Stats struct {
	Requests, Bids, Wins, Imps, Clicks, Inflight atomic.Int64
	Retrieved, Scored, EventsDropped             atomic.Int64
	SpendMicro                                   atomic.Int64
	NoBid                                        [nReasons]atomic.Int64
	StageNs                                      [nStages]atomic.Int64
}

type Bidder struct {
	u       *Universe
	naive   bool
	maxInfl int64
	maxAge  time.Duration
	public  string
	st      Stats
	events  chan []byte
	start   time.Time
}

func runBidder(args []string) {
	fs := flag.NewFlagSet("bidder", flag.ExitOnError)
	addr := fs.String("addr", ":8080", "监听地址")
	mode := fs.String("mode", "optimized", "naive：所有候选都过精排、过滤放在最后；optimized：先做便宜的过滤，粗排取前 20 再精排")
	maxInfl := fs.Int64("maxinflight", 0, "同时处理的竞价请求超过这个数就直接不出价（0 = 不限）")
	maxAge := fs.Duration("maxage", 0, "请求从 ADX 发出（X-Request-Start 头）到开始处理已经过了这么久，就直接不出价；同时在客户端断开后放弃计算（0 = 不检查）")
	public := fs.String("public", "http://127.0.0.1:8080", "写进 nurl、曝光和点击链接里的本服务地址")
	evlog := fs.String("events", "/tmp/adsim-events.log", "赢标、曝光、点击日志")
	fs.Parse(args)

	t0 := time.Now()
	b := &Bidder{u: NewUniverse(1, true), naive: *mode == "naive", maxInfl: *maxInfl, maxAge: *maxAge, public: *public,
		events: make(chan []byte, 65536), start: time.Now()}
	nIdx := 0
	for _, v := range b.u.Index {
		nIdx += len(v)
	}
	log.Printf("bidder 启动：mode=%s maxinflight=%d maxage=%v GOMAXPROCS=%d；%d 个广告计划、%d 个素材、%d 个用户画像、倒排索引 %d 个键 %d 条，加载用了 %v",
		*mode, *maxInfl, *maxAge, runtime.GOMAXPROCS(0), len(b.u.Camps), len(b.u.Ads), len(b.u.Profiles), len(b.u.Index), nIdx, time.Since(t0).Round(time.Millisecond))
	go b.eventWriter(*evlog)

	mux := http.NewServeMux()
	mux.HandleFunc("/openrtb2/bid", b.handleBid)
	mux.HandleFunc("/win", b.handleWin)
	mux.HandleFunc("/imp", b.handleImp)
	mux.HandleFunc("/click", b.handleClick)
	mux.HandleFunc("/stats", b.handleStats)
	mux.HandleFunc("/admin/reset", func(w http.ResponseWriter, r *http.Request) { b.u.ResetState(); fmt.Fprintln(w, "ok") })
	mux.HandleFunc("/admin/state", b.handleState)
	srv := &http.Server{Addr: *addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 120 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

// 日志管道：处理请求的 goroutine 只往 channel 里丢，一个后台 goroutine 批量写盘。满了就丢弃并计数，不阻塞竞价
func (b *Bidder) eventWriter(path string) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0644)
	if err != nil {
		log.Fatal(err)
	}
	w := bufio.NewWriterSize(f, 1<<20)
	tick := time.NewTicker(time.Second)
	for {
		select {
		case line := <-b.events:
			w.Write(line)
		case <-tick.C:
			w.Flush()
		}
	}
}

func (b *Bidder) event(format string, a ...any) {
	line := fmt.Sprintf(`{"ts":"%s",`+format+"}\n", append([]any{time.Now().Format("15:04:05.000")}, a...)...)
	select {
	case b.events <- []byte(line):
	default:
		b.st.EventsDropped.Add(1)
	}
}

type cand struct {
	ad     *Ad
	coarse float32
	pctr   float64
	bid    float64
}

func (b *Bidder) handleBid(w http.ResponseWriter, r *http.Request) {
	b.st.Requests.Add(1)
	n := b.st.Inflight.Add(1)
	defer b.st.Inflight.Add(-1)
	if b.maxInfl > 0 && n > b.maxInfl { // 过载保护：直接不出价，不读请求体、不做任何计算
		b.st.NoBid[rShed].Add(1)
		w.Header().Set("X-Nobid-Reason", "shed")
		w.WriteHeader(http.StatusNoContent)
		return
	}
	// 过载保护：请求在网卡、内核、Go 运行时里已经排了太久，ADX 很可能已经不等了，不必再算
	if b.maxAge > 0 {
		if us, err := strconv.ParseInt(strings.TrimPrefix(r.Header.Get("X-Request-Start"), "t="), 10, 64); err == nil && time.Since(time.UnixMicro(us)) > b.maxAge {
			b.st.NoBid[rLate].Add(1)
			w.Header().Set("X-Nobid-Reason", "late")
			w.WriteHeader(http.StatusNoContent)
			return
		}
	}
	gone := func() bool { return b.maxAge > 0 && r.Context().Err() != nil } // ADX 超时断开了连接
	var tr *Trace
	if r.Header.Get("X-Debug") == "1" {
		tr = &Trace{Mode: map[bool]string{true: "naive", false: "optimized"}[b.naive]}
	}
	t := time.Now()
	lap := func(s int, note string, a ...any) {
		now := time.Now()
		d := now.Sub(t)
		b.st.StageNs[s].Add(int64(d))
		if tr != nil {
			tr.Stages = append(tr.Stages, StageTrace{stageName[s], float64(d.Nanoseconds()) / 1000, fmt.Sprintf(note, a...)})
		}
		t = now
	}
	nobid := func(reason int, req *BidRequest) {
		b.st.NoBid[reason].Add(1)
		if tr != nil {
			tr.Result = "no bid: " + reasonName[reason]
			id := ""
			if req != nil {
				id = req.ID
			}
			code := reasonNBR[reason]
			json.NewEncoder(w).Encode(BidResponse{ID: id, NBR: &code, Ext: &RespExt{tr}})
			return
		}
		w.Header().Set("X-Nobid-Reason", reasonName[reason])
		w.WriteHeader(http.StatusNoContent)
	}

	// 1. 解析 JSON
	body, _ := io.ReadAll(r.Body)
	var req BidRequest
	if err := json.Unmarshal(body, &req); err != nil || len(req.Imp) == 0 || req.Imp[0].Banner == nil {
		lap(sParse, "%d 字节，解析失败或没有横幅广告位", len(body))
		nobid(rBadImp, &req)
		return
	}
	imp := &req.Imp[0]
	pubID, pubCat := "", ""
	if req.App != nil {
		pubID, pubCat = req.App.Publisher.ID, firstOr(req.App.Cat, "")
	} else if req.Site != nil {
		pubID, pubCat = req.Site.Publisher.ID, firstOr(req.Site.Cat, "")
	}
	lap(sParse, "%d 字节 JSON → 结构体；媒体 %s，广告位 %dx%d，底价 $%.2f，地区 %s，%s", len(body), pubID, imp.Banner.W, imp.Banner.H, imp.BidFloor, req.Device.Geo.City, req.Device.OS)

	// 2. 请求级过滤：不用看任何广告就能判断不出价的情况
	pub := b.pubByID(pubID)
	blocked := pub != nil && pub.Blocked
	if !b.naive {
		switch {
		case req.Regs.COPPA == 1:
			lap(sReqFilter, "COPPA=1（面向儿童），不投")
			nobid(rCoppa, &req)
			return
		case blocked:
			lap(sReqFilter, "媒体 %s 在品牌安全黑名单里", pubID)
			nobid(rBlockedPub, &req)
			return
		case !b.u.SizeOK[[2]int{imp.Banner.W, imp.Banner.H}]:
			lap(sReqFilter, "没有 %dx%d 的素材", imp.Banner.W, imp.Banner.H)
			nobid(rUnsupportedSize, &req)
			return
		}
		lap(sReqFilter, "通过：不是 COPPA、媒体不在黑名单、尺寸有素材")
	}

	// 3. 查用户画像（DSP 自己的数据，按 buyeruid 查，不依赖 ADX 给的标签）
	user := -1
	if strings.HasPrefix(req.User.BuyerUID, "b") {
		if v, err := strconv.Atoi(req.User.BuyerUID[1:]); err == nil && v < NUsers {
			user = v
		}
	}
	var segs []uint8
	if user >= 0 {
		segs = b.u.Profiles[user]
	}
	uemb := b.u.UserEmb(segs)
	ctx := ctxVec(&req, pubCat)
	switch {
	case user >= 0:
		lap(sProfile, "buyeruid=%s → 兴趣标签 %v", req.User.BuyerUID, segs)
	case req.User.BuyerUID == "":
		lap(sProfile, "没有 buyeruid（限制追踪或没做 cookie 同步），只能按上下文投放")
	default:
		lap(sProfile, "buyeruid=%s 不在画像库里（新用户）", req.User.BuyerUID)
	}

	// 4. 召回：倒排索引按 (地区, 系统, 尺寸) 取候选
	all := b.u.Index[IdxKey{req.Device.Geo.Region, req.Device.OS, imp.Banner.W, imp.Banner.H}]
	b.st.Retrieved.Add(int64(len(all)))
	lap(sRetrieve, "索引键 (%s, %s, %dx%d) → %d 个候选素材", req.Device.Geo.Region, req.Device.OS, imp.Banner.W, imp.Banner.H, len(all))
	if len(all) == 0 {
		nobid(rNoCandidates, &req)
		return
	}

	var cs []cand
	var nBudget, nFreq, nSeg, nBlock int
	keep := func(ad *Ad) bool {
		c := ad.Camp
		switch {
		case c.Exhausted():
			nBudget++
		case user >= 0 && b.u.Freq(user, c.Idx) >= c.FreqCap:
			nFreq++
		case len(c.Segs) > 0 && !hasAny(segs, c.Segs):
			nSeg++
		case contains(req.BCat, c.Cat) || contains(req.BAdv, c.ADomain):
			nBlock++
		default:
			return true
		}
		return false
	}

	if b.naive {
		// naive：先把所有候选都过一遍精排模型，最后才做过滤
		cs = make([]cand, len(all))
		for i, ad := range all {
			if i%32 == 0 && gone() {
				nobid(rGone, &req)
				return
			}
			cs[i] = cand{ad: ad, pctr: b.u.Model.Predict(&uemb, &ad.Emb, &ctx)}
		}
		b.st.Scored.Add(int64(len(all)))
		lap(sFine, "精排模型对全部 %d 个候选打分", len(all))
		kept := cs[:0]
		for _, c := range cs {
			if keep(c.ad) {
				kept = append(kept, c)
			}
		}
		cs = kept
		if blocked || req.Regs.COPPA == 1 || len(cs) == 0 {
			lap(sAdFilter, "打完分才过滤：预算用完 %d、频次已满 %d、人群不符 %d、类目或广告主被屏蔽 %d；黑名单媒体=%v", nBudget, nFreq, nSeg, nBlock, blocked)
			if blocked {
				nobid(rBlockedPub, &req)
			} else if req.Regs.COPPA == 1 {
				nobid(rCoppa, &req)
			} else {
				nobid(rAllFiltered, &req)
			}
			return
		}
		lap(sAdFilter, "打完分才过滤：预算用完 %d、频次已满 %d、人群不符 %d、类目或广告主被屏蔽 %d，剩 %d 个", nBudget, nFreq, nSeg, nBlock, len(cs))
	} else {
		// 5. 便宜的逐个过滤：预算、频次、人群定向、媒体屏蔽
		for _, ad := range all {
			if keep(ad) {
				cs = append(cs, cand{ad: ad})
			}
		}
		lap(sAdFilter, "预算用完 %d、频次已满 %d、人群不符 %d、类目或广告主被屏蔽 %d，剩 %d 个", nBudget, nFreq, nSeg, nBlock, len(cs))
		if len(cs) == 0 {
			nobid(rAllFiltered, &req)
			return
		}
		// 6. 粗排：向量点积，取前 TopK
		for i := range cs {
			cs[i].coarse = dot(&uemb, &cs[i].ad.Emb) + cs[i].ad.Bias + float32(cs[i].ad.Camp.CPC)*0.3
		}
		sort.Slice(cs, func(i, j int) bool { return cs[i].coarse > cs[j].coarse })
		if len(cs) > TopK {
			cs = cs[:TopK]
		}
		lap(sCoarse, "点积粗排，取前 %d 个进入精排", len(cs))
		// 7. 精排：MLP 预估点击率
		if gone() {
			nobid(rGone, &req)
			return
		}
		for i := range cs {
			cs[i].pctr = b.u.Model.Predict(&uemb, &cs[i].ad.Emb, &ctx)
		}
		b.st.Scored.Add(int64(len(cs)))
		lap(sFine, "精排模型（%d→%d→%d→1 的 MLP）对 %d 个候选打分", MLPInput, H1, H2, len(cs))
	}

	// 8. 出价：eCPM = 点击率 × 点击单价 × 1000；出价打 7 折（第二价竞价里也常做出价收缩）
	for i := range cs {
		cs[i].bid = cs[i].pctr * cs[i].ad.Camp.CPC * 1000 * 0.7
	}
	sort.Slice(cs, func(i, j int) bool { return cs[i].bid > cs[j].bid })
	if tr != nil {
		for i := 0; i < len(cs) && i < 5; i++ {
			c := cs[i]
			tr.Top = append(tr.Top, TopAd{c.ad.ID, c.ad.Camp.ID, round(float64(c.coarse), 4), round(c.pctr, 5), round(c.ad.Camp.CPC, 2), round(c.pctr*c.ad.Camp.CPC*1000, 3), round(c.bid, 3)})
		}
	}
	best := cs[0]
	if best.bid < imp.BidFloor {
		lap(sRespond, "最高出价 $%.3f 低于底价 $%.2f", best.bid, imp.BidFloor)
		nobid(rBelowFloor, &req)
		return
	}
	ad := best.ad
	bidID := fmt.Sprintf("%s-%s", req.ID, ad.ID)
	q := fmt.Sprintf("bid=%s&c=%d&a=%d&u=%d", bidID, ad.Camp.Idx, ad.Idx, user)
	land := url.QueryEscape("https://" + ad.Camp.ADomain + "/landing?crid=" + ad.ID)
	adm := fmt.Sprintf(`<a href="%s/click?%s&r=%s"><img src="https://cdn.dsp-lab.example/cr/%s_%dx%d.jpg" width="%d" height="%d"></a><img src="%s/imp?%s" width="1" height="1">`,
		b.public, q, land, ad.ID, ad.W, ad.H, ad.W, ad.H, b.public, q)
	resp := BidResponse{ID: req.ID, BidID: bidID, Cur: "USD", SeatBid: []SeatBid{{Seat: "dsp-lab", Bid: []Bid{{
		ID: bidID, ImpID: imp.ID, Price: round(best.bid, 4), AdID: ad.ID, CID: ad.Camp.ID, CrID: ad.ID,
		NURL: b.public + "/win?" + q + "&price=${AUCTION_PRICE}", BURL: b.public + "/imp?" + q + "&billing=1",
		AdM: adm, ADomain: []string{ad.Camp.ADomain}, Cat: []string{ad.Camp.Cat}, W: ad.W, H: ad.H}}}}}
	if tr != nil {
		tr.Result = fmt.Sprintf("bid $%.4f CPM，素材 %s（计划 %s）", best.bid, ad.ID, ad.Camp.ID)
		resp.Ext = &RespExt{tr}
	}
	out, _ := json.Marshal(resp)
	lap(sRespond, "出价 $%.4f，生成 %d 字节的 BidResponse", best.bid, len(out))
	if tr != nil { // 把 respond 阶段也写进去，再编码一次
		out, _ = json.Marshal(resp)
	}
	b.st.Bids.Add(1)
	w.Header().Set("Content-Type", "application/json")
	w.Write(out)
}

func (b *Bidder) handleWin(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	price, _ := strconv.ParseFloat(q.Get("price"), 64)
	c, _ := strconv.Atoi(q.Get("c"))
	user, _ := strconv.Atoi(q.Get("u"))
	if c < 0 || c >= len(b.u.Camps) {
		http.Error(w, "bad campaign", 400)
		return
	}
	camp := b.u.Camps[c]
	micro := int64(price / 1000 * 1e6) // CPM → 单次展示的花费
	camp.spentMicro.Add(micro)
	b.st.SpendMicro.Add(micro)
	freq := 0
	if user >= 0 {
		freq = b.u.AddFreq(user, c)
	}
	b.st.Wins.Add(1)
	b.event(`"type":"win","bid":"%s","campaign":"%s","ad":"%s","user":%d,"price_cpm":%.4f,"cost_usd":%.6f,"user_freq":%d`, q.Get("bid"), camp.ID, adName(q), user, price, float64(micro)/1e6, freq)
	w.WriteHeader(http.StatusOK)
}

var gif = []byte("GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff\x21\xf9\x04\x01\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b")

func (b *Bidder) handleImp(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	b.st.Imps.Add(1)
	b.event(`"type":"imp","bid":"%s","ad":"%s","billing":%t`, q.Get("bid"), adName(q), q.Get("billing") == "1")
	w.Header().Set("Content-Type", "image/gif")
	w.Write(gif)
}

func (b *Bidder) handleClick(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	b.st.Clicks.Add(1)
	b.event(`"type":"click","bid":"%s","ad":"%s"`, q.Get("bid"), adName(q))
	http.Redirect(w, r, q.Get("r"), http.StatusFound)
}

func (b *Bidder) handleStats(w http.ResponseWriter, r *http.Request) {
	var ru syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	m := map[string]any{
		"uptime_s":       time.Since(b.start).Seconds(),
		"cpu_s":          tv(ru.Utime) + tv(ru.Stime),
		"requests":       b.st.Requests.Load(),
		"bids":           b.st.Bids.Load(),
		"wins":           b.st.Wins.Load(),
		"imps":           b.st.Imps.Load(),
		"clicks":         b.st.Clicks.Load(),
		"spend_usd":      float64(b.st.SpendMicro.Load()) / 1e6,
		"retrieved":      b.st.Retrieved.Load(),
		"scored":         b.st.Scored.Load(),
		"events_dropped": b.st.EventsDropped.Load(),
		"inflight":       b.st.Inflight.Load(),
		"gc_count":       ms.NumGC,
		"gc_pause_ms":    float64(ms.PauseTotalNs) / 1e6,
		"heap_mb":        float64(ms.HeapAlloc) / (1 << 20),
		"goroutines":     runtime.NumGoroutine(),
		"ncpu":           runtime.NumCPU(),
	}
	nb := map[string]int64{}
	for i := range b.st.NoBid {
		nb[reasonName[i]] = b.st.NoBid[i].Load()
	}
	m["nobid"] = nb
	sn := map[string]float64{}
	for i := range b.st.StageNs {
		sn[stageName[i]] = float64(b.st.StageNs[i].Load()) / 1e9
	}
	m["stage_s"] = sn
	json.NewEncoder(w).Encode(m)
}

func (b *Bidder) handleState(w http.ResponseWriter, r *http.Request) {
	c, _ := strconv.Atoi(r.URL.Query().Get("c"))
	user, _ := strconv.Atoi(r.URL.Query().Get("u"))
	if c < 0 || c >= len(b.u.Camps) {
		http.Error(w, "bad campaign", 400)
		return
	}
	camp := b.u.Camps[c]
	m := map[string]any{"campaign": camp.ID, "budget_usd": round(camp.BudgetUSD, 2), "spent_usd": camp.SpentUSD(), "freq_cap": camp.FreqCap}
	if user >= 0 {
		m["user"] = fmt.Sprintf("b%07d", user)
		m["user_freq"] = b.u.Freq(user, c)
	}
	json.NewEncoder(w).Encode(m)
}

func (b *Bidder) pubByID(id string) *Pub {
	if len(id) == 6 && strings.HasPrefix(id, "pub") {
		if i, err := strconv.Atoi(id[3:]); err == nil && i < len(b.u.Pubs) {
			return b.u.Pubs[i]
		}
	}
	return nil
}

// 上下文特征：把设备类型、网络、系统、媒体类目、广告位位置哈希到 16 维
func ctxVec(req *BidRequest, cat string) (v [CtxDim]float32) {
	feats := []string{"dt=" + strconv.Itoa(req.Device.DeviceType), "ct=" + strconv.Itoa(req.Device.ConnectionType),
		"os=" + req.Device.OS, "cat=" + cat, "pos=" + strconv.Itoa(req.Imp[0].Banner.Pos), "instl=" + strconv.Itoa(req.Imp[0].Instl)}
	for _, f := range feats {
		h := fnv.New32a()
		h.Write([]byte(f))
		x := h.Sum32()
		sign := float32(1)
		if x&0x80000000 != 0 {
			sign = -1
		}
		v[x%CtxDim] += sign * 0.5
	}
	return
}

func hasAny(have, want []uint8) bool {
	for _, w := range want {
		for _, h := range have {
			if h == w {
				return true
			}
		}
	}
	return false
}

func contains(ss []string, s string) bool {
	for _, x := range ss {
		if x == s {
			return true
		}
	}
	return false
}

func firstOr(ss []string, d string) string {
	if len(ss) > 0 {
		return ss[0]
	}
	return d
}

func round(x float64, n int) float64 {
	p := 1.0
	for i := 0; i < n; i++ {
		p *= 10
	}
	return float64(int64(x*p+0.5)) / p
}

func tv(t syscall.Timeval) float64 { return float64(t.Sec) + float64(t.Usec)/1e6 }

func adName(q url.Values) string {
	i, _ := strconv.Atoi(q.Get("a"))
	return fmt.Sprintf("a%05d", i)
}
