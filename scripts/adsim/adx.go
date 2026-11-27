package main

// ADX（广告交易平台）模拟器，同时也是压测工具。
//   adsim adx once -want bid      找一个会出价的请求，打印完整的端到端流程
//   adsim adx once -want <原因>   找一个因为这个原因不出价的请求，打印处理过程
//   adsim adx load -qps 500,1000  按泊松分布开环发请求，每档统计延迟、出价率、竞价服务的 CPU

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"math/rand"
	"net/http"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var devices = map[string][][3]string{ // make, model, osv
	"iOS":     {{"Apple", "iPhone15,2", "17.5"}, {"Apple", "iPhone16,1", "18.1"}, {"Apple", "iPhone14,5", "16.7"}},
	"Android": {{"Google", "Pixel 8", "14"}, {"Samsung", "SM-S911B", "14"}, {"Sony", "XQ-DQ72", "13"}, {"Sharp", "A302SH", "13"}},
}

// GenRequest 生成一个竞价请求，并给出这次拍卖里其他竞价方的最高出价（ADX 自己知道，竞价服务不知道）
func GenRequest(u *Universe, r *rand.Rand) (*BidRequest, float64) {
	pub := u.Pubs[int(float64(NPub)*math.Pow(r.Float64(), 2))]
	rg := Regions[0]
	{
		tot := 0.0
		for _, x := range Regions {
			tot += x.W
		}
		v := r.Float64() * tot
		for _, x := range Regions {
			if v -= x.W; v < 0 {
				rg = x
				break
			}
		}
	}
	osName := "Android"
	if r.Float64() < 0.45 {
		osName = "iOS"
	}
	dv := devices[osName][r.Intn(len(devices[osName]))]
	sz := pickSize(r, Sizes)
	floor := sz.Floor[0] + r.Float64()*(sz.Floor[1]-sz.Floor[0])
	floor = math.Round(floor*100) / 100

	req := &BidRequest{
		ID: fmt.Sprintf("%016x", r.Uint64()), AT: 2, TMax: 100, Cur: []string{"USD"},
		BCat:   []string{"IAB25", "IAB26"},
		Source: Source{TID: fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", r.Uint32(), r.Intn(65536), r.Intn(65536), r.Intn(65536), r.Int63n(1<<48))},
		Regs:   Regs{},
		Imp: []Imp{{ID: "1", TagID: fmt.Sprintf("%s-slot%d", pub.ID, r.Intn(4)), Instl: sz.Instl, BidFloor: floor, BidFloorCur: "USD", Secure: 1,
			Banner: &Banner{W: sz.W, H: sz.H, Format: []Format{{sz.W, sz.H}}, Pos: []int{1, 1, 3}[r.Intn(3)]}}},
		Device: Device{
			IP:         fmt.Sprintf("203.0.113.%d", 1+r.Intn(254)),
			Geo:        Geo{Country: "JPN", Region: rg.Code, City: rg.City, Lat: math.Round((rg.Lat+r.NormFloat64()*0.05)*1e4) / 1e4, Lon: math.Round((rg.Lon+r.NormFloat64()*0.05)*1e4) / 1e4, Type: 2},
			DeviceType: 4, Make: dv[0], Model: dv[1], OS: osName, OSV: dv[2], ConnectionType: []int{2, 2, 6, 7}[r.Intn(4)], Language: "ja",
		},
	}
	if osName == "iOS" {
		req.Device.UA = "Mozilla/5.0 (iPhone; CPU iPhone OS " + strings.ReplaceAll(dv[2], ".", "_") + " like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
	} else {
		req.Device.UA = "Mozilla/5.0 (Linux; Android " + dv[2] + "; " + dv[1] + ") AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36"
	}
	if pub.IsApp {
		req.App = &App{ID: "app-" + pub.ID, Name: pub.Name, Bundle: pub.Bundle, StoreURL: "https://apps.example/" + pub.Bundle, Cat: []string{pub.Cat}, Publisher: Publisher{ID: pub.ID, Name: pub.Name + " Inc."}}
	} else {
		req.Site = &Site{ID: "site-" + pub.ID, Domain: pub.Domain, Page: "https://" + pub.Domain + "/article/" + strconv.Itoa(r.Intn(100000)), Cat: []string{pub.Cat}, Publisher: Publisher{ID: pub.ID, Name: pub.Name + " Inc."}}
	}
	// 用户：10% 限制追踪（没有 ID），15% 是 DSP 不认识的新用户，其余是画像库里的用户（活跃用户出现得更频繁）
	switch x := r.Float64(); {
	case x < 0.10:
		req.Device.Lmt = 1
		req.User = User{ID: fmt.Sprintf("x%012x", r.Int63n(1<<48))}
	default:
		uid := int(float64(NUsers) * math.Pow(r.Float64(), 2))
		if x < 0.25 {
			uid = NUsers + r.Intn(NUsers)
		}
		req.Device.IFA = fmt.Sprintf("%08x-%04x-4%03x-a%03x-%012x", uint32(uid*2654435761), uid%65536, uid%4096, (uid/7)%4096, uid)
		req.User = User{ID: fmt.Sprintf("x%012x", uid*31+7), BuyerUID: fmt.Sprintf("b%07d", uid), YOB: 1960 + r.Intn(46), Gender: []string{"M", "F", "O"}[r.Intn(3)],
			Data: []Data{{ID: "adx-dmp", Name: "exchange audience", Segment: []Segment{{fmt.Sprintf("x-%d", r.Intn(40))}, {fmt.Sprintf("x-%d", 40+r.Intn(40))}}}}}
	}
	if r.Float64() < 0.1 {
		req.BAdv = []string{fmt.Sprintf("brand%03d.example", r.Intn(120))}
	}
	if r.Float64() < 0.005 {
		req.Regs.COPPA = 1
	}
	// 其他竞价方的最高出价：对数正态，中位数约为底价的 2.5 倍
	comp := math.Exp(math.Log(floor*2.5) + r.NormFloat64()*0.6)
	return req, comp
}

// 第二价拍卖：最高价赢，成交价 = max(第二高价, 底价) + 0.01
func auction(our, comp, floor float64) (win bool, clear float64) {
	if our < floor || our <= comp {
		return false, 0
	}
	return true, math.Max(comp, floor) + 0.01
}

func runADX(args []string) {
	if len(args) == 0 {
		log.Fatal("用法：adsim adx once|load ...")
	}
	switch args[0] {
	case "once":
		runOnce(args[1:])
	case "load":
		runLoad(args[1:])
	default:
		log.Fatal("未知子命令 ", args[0])
	}
}

func pretty(v any) string {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	enc.Encode(v)
	return strings.TrimRight(buf.String(), "\n")
}

func getJSON(url string) map[string]any {
	resp, err := http.Get(url)
	if err != nil {
		log.Fatal(err)
	}
	defer resp.Body.Close()
	m := map[string]any{}
	json.NewDecoder(resp.Body).Decode(&m)
	return m
}

func runOnce(args []string) {
	fs := flag.NewFlagSet("once", flag.ExitOnError)
	bidder := fs.String("bidder", "http://127.0.0.1:8080", "竞价服务地址")
	want := fs.String("want", "win", "win（出价并赢得拍卖）、bid（出价，输赢不限），或某个不出价原因（blocked_publisher、unsupported_size、all_filtered、below_floor……）")
	from := fs.Int("from", 1, "从第几个随机种子开始找")
	fs.Parse(args)
	u := NewUniverse(1, false)
	cl := &http.Client{Timeout: 2 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

	for seed := *from; seed < *from+100000; seed++ {
		r := rand.New(rand.NewSource(int64(seed)))
		req, comp := GenRequest(u, r)
		body, _ := json.Marshal(req)
		hreq, _ := http.NewRequest("POST", *bidder+"/openrtb2/bid", bytes.NewReader(body))
		hreq.Header.Set("Content-Type", "application/json")
		hreq.Header.Set("X-OpenRTB-Version", "2.6")
		hreq.Header.Set("X-Debug", "1")
		t0 := time.Now()
		resp, err := cl.Do(hreq)
		if err != nil {
			log.Fatal(err)
		}
		rb, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		lat := time.Since(t0)
		var br BidResponse
		json.Unmarshal(rb, &br)
		isBid := len(br.SeatBid) > 0
		if br.Ext == nil || br.Ext.Debug == nil {
			log.Fatalf("响应里没有调试信息：%s", rb)
		}
		tr := br.Ext.Debug
		wantBid := *want == "bid" || *want == "win"
		if wantBid != isBid || (!isBid && !strings.HasSuffix(tr.Result, *want)) {
			continue
		}
		if *want == "win" {
			if ok, _ := auction(br.SeatBid[0].Bid[0].Price, comp, req.Imp[0].BidFloor); !ok {
				continue
			}
		}

		fmt.Printf("（随机种子 %d）\n\n== 1. ADX → 竞价服务：POST %s/openrtb2/bid（%d 字节）==\n\n%s\n", seed, *bidder, len(body), pretty(req))
		br.Ext = nil
		if !isBid {
			fmt.Printf("\n== 2. 竞价服务的回答（调试模式下是 200 + nbr；正常模式是 HTTP 204 无内容），耗时 %.2f ms ==\n\n%s\n", ms(lat), pretty(br))
			printTrace(tr)
			return
		}
		bid := br.SeatBid[0].Bid[0]
		fmt.Printf("\n== 2. 竞价服务 → ADX：HTTP %d，耗时 %.2f ms（tmax=%d ms）==\n\n%s\n", resp.StatusCode, ms(lat), req.TMax, pretty(br))
		printTrace(tr)

		c, _ := strconv.Atoi(strings.TrimPrefix(bid.CID, "c"))
		uq := -1
		if strings.HasPrefix(req.User.BuyerUID, "b") {
			uq, _ = strconv.Atoi(req.User.BuyerUID[1:])
			if uq >= NUsers {
				uq = -1
			}
		}
		stateURL := fmt.Sprintf("%s/admin/state?c=%d&u=%d", *bidder, c, uq)
		before := getJSON(stateURL)

		floor := req.Imp[0].BidFloor
		others := []float64{comp, comp * (0.5 + r.Float64()*0.4), comp * (0.2 + r.Float64()*0.4)}
		win, clear := auction(bid.Price, comp, floor)
		fmt.Printf("\n== 4. ADX 拍卖（at=2 第二价）==\n\n")
		fmt.Printf("  底价                $%.2f\n  dsp-lab（我们）     $%.4f\n", floor, bid.Price)
		for i, o := range others {
			fmt.Printf("  其他竞价方 %d        $%.4f\n", i+1, o)
		}
		if !win {
			fmt.Printf("  结果：输了（最高价 $%.4f 是别人的），ADX 不会通知我们（没有用 lurl）\n", comp)
			return
		}
		fmt.Printf("  结果：赢了。成交价 = max(第二高价 $%.4f, 底价 $%.2f) + 0.01 = $%.4f CPM，即这次展示花 $%.6f\n", comp, floor, clear, clear/1000)

		nurl := strings.ReplaceAll(bid.NURL, "${AUCTION_PRICE}", strconv.FormatFloat(clear, 'f', 4, 64))
		fmt.Printf("\n== 5. ADX → 竞价服务：赢标通知（nurl，宏 ${AUCTION_PRICE} 替换成成交价）==\n\n  GET %s\n", nurl)
		fmt.Printf("  → HTTP %d\n", hit(cl, nurl).StatusCode)

		fmt.Printf("\n== 6. ADX 把 adm 交给媒体，App 渲染素材 ==\n\n  adm = %s\n", bid.AdM)
		impURL := extract(bid.AdM, `<img src="`, `/imp?`)
		fmt.Printf("\n  曝光像素  GET %s\n  → HTTP %d（%s）\n", impURL, hit(cl, impURL).StatusCode, "1x1 GIF")
		fmt.Printf("  计费回调  GET %s\n  → HTTP %d\n", bid.BURL, hit(cl, bid.BURL).StatusCode)

		clickURL := extract(bid.AdM, `<a href="`, `/click?`)
		cr := hit(cl, clickURL)
		fmt.Printf("\n== 7. 用户点击了广告 ==\n\n  GET %s\n  → HTTP %d，Location: %s\n", clickURL, cr.StatusCode, cr.Header.Get("Location"))

		after := getJSON(stateURL)
		fmt.Printf("\n== 8. 竞价服务里的状态变化（GET /admin/state）==\n\n  之前：%s\n  之后：%s\n", compact(before), compact(after))
		return
	}
	log.Fatal("没找到符合条件的请求")
}

func printTrace(tr *Trace) {
	fmt.Printf("\n== 3. 竞价服务内部的处理过程（ext.debug，mode=%s）==\n\n", tr.Mode)
	fmt.Printf("  %-11s %9s  %s\n", "阶段", "耗时(µs)", "说明")
	tot := 0.0
	for _, s := range tr.Stages {
		fmt.Printf("  %-11s %9.1f  %s\n", s.Name, s.Us, s.Note)
		tot += s.Us
	}
	fmt.Printf("  %-11s %9.1f\n", "合计", tot)
	if len(tr.Top) > 0 {
		fmt.Printf("\n  出价最高的几个候选：\n  %-7s %-6s %8s %9s %6s %8s %8s\n", "素材", "计划", "粗排分", "点击率", "CPC$", "eCPM$", "出价$")
		for _, t := range tr.Top {
			fmt.Printf("  %-7s %-6s %8.3f %8.3f%% %6.2f %8.3f %8.3f\n", t.Ad, t.Campaign, t.Coarse, t.PCTR*100, t.CPC, t.ECPM, t.Bid)
		}
	}
	fmt.Printf("\n  结果：%s\n", tr.Result)
}

func hit(cl *http.Client, url string) *http.Response {
	resp, err := cl.Get(url)
	if err != nil {
		log.Fatal(err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	return resp
}

// 从 adm 里取出曝光像素或点击链接
func extract(adm, prefix, must string) string {
	for i := 0; ; {
		j := strings.Index(adm[i:], prefix)
		if j < 0 {
			return ""
		}
		s := adm[i+j+len(prefix):]
		s = s[:strings.IndexByte(s, '"')]
		if strings.Contains(s, must) {
			return strings.ReplaceAll(s, "&amp;", "&")
		}
		i += j + len(prefix)
	}
}

func compact(m map[string]any) string {
	b, _ := json.Marshal(m)
	return string(b)
}

func ms(d time.Duration) float64 { return float64(d.Nanoseconds()) / 1e6 }

// ---------------- 压测 ----------------

type poolItem struct {
	body  []byte
	floor float64
	comp  float64
}

type stepResult struct {
	sent, done, bids, nobid, shed, timeouts, errs atomic.Int64
	wins, imps, clicks, followErr                 atomic.Int64
	lat                                           []float32
	nlat                                          atomic.Int64
}

func runLoad(args []string) {
	fs := flag.NewFlagSet("load", flag.ExitOnError)
	bidder := fs.String("bidder", "http://127.0.0.1:8080", "竞价服务地址")
	qpsList := fs.String("qps", "500,1000", "每一档的目标 QPS，逗号分隔")
	dur := fs.Int("dur", 20, "每一档统计多少秒")
	warm := fs.Int("warm", 3, "每一档先预热多少秒（不统计）")
	pool := fs.Int("pool", 20000, "预先生成多少个不同的请求")
	follow := fs.Bool("follow", true, "赢了以后是否发赢标通知、曝光、计费、点击")
	timeout := fs.Int("timeout", 100, "ADX 等多久算超时（毫秒，等于请求里的 tmax）")
	fs.Parse(args)

	u := NewUniverse(1, false)
	r := rand.New(rand.NewSource(42))
	items := make([]poolItem, *pool)
	totalBytes := 0
	for i := range items {
		req, comp := GenRequest(u, r)
		req.TMax = *timeout
		b, _ := json.Marshal(req)
		items[i] = poolItem{b, req.Imp[0].BidFloor, comp}
		totalBytes += len(b)
	}
	fmt.Printf("# 预生成 %d 个竞价请求，平均 %d 字节；超时 %d ms；每档预热 %ds、统计 %ds；赢标后回调=%v\n", *pool, totalBytes / *pool, *timeout, *warm, *dur, *follow)

	tr := &http.Transport{MaxIdleConns: 20000, MaxIdleConnsPerHost: 20000, IdleConnTimeout: 90 * time.Second, DisableCompression: true}
	cl := &http.Client{Transport: tr}
	fcl := &http.Client{Transport: tr, Timeout: 2 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

	fmt.Printf("\n| 目标 QPS | 实际 QPS | 出价率 | 竞得率 | p50 | p90 | p99 | p99.9 | 超时 | 过载丢弃 | 竞价机 CPU | 每请求 CPU | 每请求精排 | 压测机 CPU |\n")
	fmt.Printf("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|\n")
	var details []string
	for _, qs := range strings.Split(*qpsList, ",") {
		qps, _ := strconv.Atoi(strings.TrimSpace(qs))
		http.Post(*bidder+"/admin/reset", "text/plain", nil)
		res := &stepResult{lat: make([]float32, int(float64(qps**dur)*1.3)+1000)}
		var s0, s1 map[string]any
		var cpu0, cpu1 float64
		var wg sync.WaitGroup
		rr := rand.New(rand.NewSource(int64(qps)))
		start := time.Now()
		warmEnd := start.Add(time.Duration(*warm) * time.Second)
		end := warmEnd.Add(time.Duration(*dur) * time.Second)
		snap := func(m *map[string]any, c *float64) { *m = getJSON(*bidder + "/stats"); *c = selfCPU() }
		go func() { time.Sleep(time.Until(warmEnd)); snap(&s0, &cpu0) }()
		next := 0.0
		i := rr.Intn(len(items))
		for {
			next += rr.ExpFloat64() / float64(qps)
			at := start.Add(time.Duration(next * float64(time.Second)))
			if at.After(end) {
				break
			}
			if d := time.Until(at); d > 0 {
				time.Sleep(d)
			}
			it := &items[i]
			i = (i + 1) % len(items)
			rec := !at.Before(warmEnd)
			seed := rr.Int63()
			wg.Add(1)
			go func() {
				defer wg.Done()
				fire(cl, fcl, *bidder, it, at, time.Duration(*timeout)*time.Millisecond, rec, res, *follow, seed)
			}()
		}
		time.Sleep(time.Until(end))
		snap(&s1, &cpu1)
		wg.Wait()
		time.Sleep(500 * time.Millisecond)

		n := int(res.nlat.Load())
		lat := res.lat[:n]
		for k := int64(0); k < res.timeouts.Load(); k++ {
			lat = append(lat, float32(math.Inf(1)))
		}
		sort.Slice(lat, func(a, b int) bool { return lat[a] < lat[b] })
		pct := func(p float64) string {
			if len(lat) == 0 {
				return "-"
			}
			v := lat[int(math.Min(float64(len(lat)-1), p*float64(len(lat))))]
			if math.IsInf(float64(v), 1) {
				return fmt.Sprintf("**>%d**", *timeout)
			}
			return fmt.Sprintf("%.2f", v)
		}
		total := float64(res.done.Load() + res.timeouts.Load() + res.errs.Load())
		d := func(k string) float64 { return num(s1[k]) - num(s0[k]) }
		reqs := d("requests")
		wall := num(s1["uptime_s"]) - num(s0["uptime_s"])
		ncpu := num(s1["ncpu"])
		bcpu := d("cpu_s")
		bids := float64(res.bids.Load())
		fmt.Printf("| %d | %.0f | %.1f%% | %.1f%% | %s | %s | %s | %s | %.2f%% | %.2f%% | %.0f%% | %.3f ms | %.1f | %.0f%% |\n",
			qps, total/float64(*dur), 100*bids/total, 100*float64(res.wins.Load())/math.Max(bids, 1),
			pct(0.5), pct(0.9), pct(0.99), pct(0.999), 100*float64(res.timeouts.Load())/total, 100*float64(res.shed.Load())/total,
			100*bcpu/wall/ncpu, 1000*bcpu/math.Max(reqs, 1), d("scored")/math.Max(reqs, 1), 100*(cpu1-cpu0)/wall/float64(numCPU()))

		st0, _ := s0["stage_s"].(map[string]any)
		st1, _ := s1["stage_s"].(map[string]any)
		var sb strings.Builder
		fmt.Fprintf(&sb, "QPS %d：各阶段平均耗时（µs/请求）", qps)
		for _, k := range stageName {
			fmt.Fprintf(&sb, " %s=%.1f", k, 1e6*(num(st1[k])-num(st0[k]))/math.Max(reqs, 1))
		}
		nb0, _ := s0["nobid"].(map[string]any)
		nb1, _ := s1["nobid"].(map[string]any)
		fmt.Fprintf(&sb, "\n    不出价原因：")
		for _, k := range reasonName {
			if v := num(nb1[k]) - num(nb0[k]); v > 0 {
				fmt.Fprintf(&sb, " %s=%.1f%%", k, 100*v/math.Max(reqs, 1))
			}
		}
		fmt.Fprintf(&sb, "\n    经济指标：竞得 %d，曝光 %d，点击 %d，花费 $%.2f；回调失败 %d；GC %d 次，暂停共 %.1f ms；goroutine %v，堆 %.0f MB；日志丢弃 %.0f",
			res.wins.Load(), res.imps.Load(), res.clicks.Load(), d("spend_usd"), res.followErr.Load(), int(d("gc_count")), d("gc_pause_ms"), s1["goroutines"], num(s1["heap_mb"]), d("events_dropped"))
		details = append(details, sb.String())
		time.Sleep(2 * time.Second)
	}
	fmt.Println()
	for _, s := range details {
		fmt.Println(s)
	}
}

func fire(cl, fcl *http.Client, bidder string, it *poolItem, at time.Time, timeout time.Duration, rec bool, res *stepResult, follow bool, seed int64) {
	ctx, cancel := context.WithDeadline(context.Background(), at.Add(timeout))
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "POST", bidder+"/openrtb2/bid", bytes.NewReader(it.body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Request-Start", "t="+strconv.FormatInt(at.UnixMicro(), 10)) // 计划发出的时刻，像负载均衡加的同名头
	req.Header.Set("X-OpenRTB-Version", "2.6")
	resp, err := cl.Do(req)
	var body []byte
	if err == nil {
		body, err = io.ReadAll(resp.Body)
		resp.Body.Close()
	}
	lat := time.Since(at)
	if !rec {
		return
	}
	if err != nil {
		if ctx.Err() != nil {
			res.timeouts.Add(1) // 超时：ADX 把这次出价当作没有
		} else {
			res.errs.Add(1)
		}
		return
	}
	res.done.Add(1)
	if k := res.nlat.Add(1) - 1; int(k) < len(res.lat) {
		res.lat[k] = float32(ms(lat))
	} else {
		res.nlat.Add(-1)
	}
	if resp.StatusCode == http.StatusNoContent {
		if nr := resp.Header.Get("X-Nobid-Reason"); nr == "shed" || nr == "late" {
			res.shed.Add(1)
		}
		res.nobid.Add(1)
		return
	}
	res.bids.Add(1)
	if !follow {
		return
	}
	var br BidResponse
	if json.Unmarshal(body, &br) != nil || len(br.SeatBid) == 0 {
		return
	}
	b := br.SeatBid[0].Bid[0]
	win, clear := auction(b.Price, it.comp, it.floor)
	if !win {
		return
	}
	res.wins.Add(1)
	r := rand.New(rand.NewSource(seed))
	get := func(u string) {
		resp, err := fcl.Get(u)
		if err != nil {
			res.followErr.Add(1)
			return
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
	}
	get(strings.ReplaceAll(b.NURL, "${AUCTION_PRICE}", strconv.FormatFloat(clear, 'f', 4, 64)))
	if r.Float64() < 0.9 { // 90% 的赢标最终真的展示出来
		res.imps.Add(1)
		get(extract(b.AdM, `<img src="`, `/imp?`))
		get(b.BURL)
		if r.Float64() < 0.004 { // 点击率约 0.4%
			res.clicks.Add(1)
			get(extract(b.AdM, `<a href="`, `/click?`))
		}
	}
}

func num(v any) float64 {
	f, _ := v.(float64)
	return f
}

func selfCPU() float64 {
	var ru syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	return tv(ru.Utime) + tv(ru.Stime)
}

func numCPU() int { return runtime.NumCPU() }
