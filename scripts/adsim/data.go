package main

// 模拟数据：广告计划、素材、用户画像、媒体、点击率模型。
// 竞价服务和 ADX 用同一个随机种子生成同一份"世界"，但各自只用自己该知道的部分：
// ADX 只用媒体列表；竞价服务用广告计划、用户画像和模型。

import (
	"fmt"
	"math"
	"math/rand"
	"sync"
	"sync/atomic"
)

const (
	EmbDim   = 32        // 用户和广告的向量维度
	CtxDim   = 16        // 上下文特征（设备、网络、媒体类目……）哈希后的维度
	NSeg     = 100       // DSP 自己的兴趣人群标签数
	NUsers   = 1_000_000 // DSP 认识的用户数
	NPub     = 500       // 媒体（App / 网站）数
	NCamp    = 300       // 广告计划数
	TopK     = 20        // 优化模式下进入精排的候选数
	H1, H2   = 128, 64   // 精排模型两层隐藏层的宽度
	MLPInput = EmbDim*3 + CtxDim
)

type Region struct {
	Code, City  string
	W, Lat, Lon float64
}

var Regions = []Region{
	{"13", "Tokyo", 30, 35.68, 139.69}, {"27", "Osaka", 12, 34.69, 135.50}, {"14", "Yokohama", 9, 35.44, 139.64},
	{"23", "Nagoya", 7, 35.18, 136.91}, {"11", "Saitama", 6, 35.86, 139.65}, {"01", "Sapporo", 5, 43.06, 141.35},
	{"40", "Fukuoka", 5, 33.59, 130.40}, {"12", "Chiba", 5, 35.61, 140.12}, {"28", "Kobe", 4, 34.69, 135.20},
	{"26", "Kyoto", 3, 35.01, 135.77}, {"04", "Sendai", 3, 38.27, 140.87}, {"34", "Hiroshima", 3, 34.39, 132.46},
}

type Size struct {
	W, H   int
	Weight float64
	Instl  int
	Floor  [2]float64 // 底价范围（CPM，美元）
}

// 468x60 这个尺寸没有任何素材，用来演示"尺寸不支持"的请求
var Sizes = []Size{
	{320, 50, 40, 0, [2]float64{0.2, 0.8}}, {300, 250, 28, 0, [2]float64{0.6, 2.0}}, {728, 90, 8, 0, [2]float64{0.4, 1.2}},
	{320, 480, 10, 1, [2]float64{1.5, 4.0}}, {300, 600, 6, 0, [2]float64{1.0, 3.0}}, {468, 60, 8, 0, [2]float64{0.2, 0.6}},
}

var IABCats = []string{"IAB1", "IAB2", "IAB3", "IAB5", "IAB7", "IAB8", "IAB9", "IAB12", "IAB13", "IAB17", "IAB18", "IAB19", "IAB20", "IAB22"}

type Pub struct {
	Idx     int
	ID      string
	Name    string
	IsApp   bool
	Bundle  string
	Domain  string
	Cat     string
	Blocked bool // DSP 的品牌安全黑名单
}

type Campaign struct {
	Idx        int
	ID         string
	ADomain    string
	Cat        string
	Regions    map[string]bool // nil 表示不限地区
	OS         string          // "" 表示不限
	Segs       []uint8         // 要求用户至少有其中一个兴趣标签；空表示不限
	CPC        float64         // 广告主愿意为一次点击付多少钱（美元）
	BudgetUSD  float64         // 预算
	FreqCap    int             // 同一个用户最多看几次
	Ads        []*Ad
	spentMicro atomic.Int64
}

type Ad struct {
	Idx  int
	ID   string
	Camp *Campaign
	W, H int
	Emb  [EmbDim]float32
	Bias float32
}

type IdxKey struct {
	Region, OS string
	W, H       int
}

type MLP struct {
	W1 []float32 // [MLPInput][H1]
	B1 [H1]float32
	W2 []float32 // [H1][H2]
	B2 [H2]float32
	W3 [H2]float32
	B3 float32
}

type Universe struct {
	Pubs     []*Pub
	Camps    []*Campaign
	Ads      []*Ad
	Index    map[IdxKey][]*Ad
	SizeOK   map[[2]int]bool
	SegEmb   [NSeg][EmbDim]float32
	Model    *MLP
	Profiles [][]uint8 // 用户画像：用户编号 → 兴趣标签（只有竞价服务加载）

	freqMu [64]sync.Mutex
	freq   [64]map[uint64]uint16 // (用户, 广告计划) → 已展示次数
}

// splitmix64：按用户编号确定性地生成画像，不必为每个用户建一个 rand.Rand
type sm struct{ s uint64 }

func (r *sm) u64() uint64 {
	r.s += 0x9e3779b97f4a7c15
	z := r.s
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return z ^ (z >> 31)
}
func (r *sm) f64() float64 { return float64(r.u64()>>11) / (1 << 53) }

// 兴趣标签的热度不均匀：编号小的标签人多
func skewSeg(x float64) uint8 { return uint8(float64(NSeg) * x * x) }

func UserSegments(u int) []uint8 {
	r := sm{uint64(u)*7919 + 17}
	k := 3 + int(r.u64()%10)
	out := make([]uint8, 0, k)
	for len(out) < k {
		s := skewSeg(r.f64())
		dup := false
		for _, x := range out {
			dup = dup || x == s
		}
		if !dup {
			out = append(out, s)
		}
	}
	return out
}

func randEmb(r *rand.Rand, scale float64) (e [EmbDim]float32) {
	for i := range e {
		e[i] = float32(r.NormFloat64() * scale)
	}
	return
}

func NewUniverse(seed int64, loadProfiles bool) *Universe {
	r := rand.New(rand.NewSource(seed))
	u := &Universe{Index: map[IdxKey][]*Ad{}, SizeOK: map[[2]int]bool{}}

	for i := 0; i < NPub; i++ {
		p := &Pub{Idx: i, ID: fmt.Sprintf("pub%03d", i), IsApp: r.Float64() < 0.8, Cat: IABCats[r.Intn(len(IABCats))], Blocked: i%50 == 7}
		if p.IsApp {
			p.Name = fmt.Sprintf("Example App %03d", i)
			p.Bundle = fmt.Sprintf("com.example.app%03d", i)
		} else {
			p.Name = fmt.Sprintf("Example Site %03d", i)
			p.Domain = fmt.Sprintf("site%03d.example", i)
		}
		u.Pubs = append(u.Pubs, p)
	}
	for s := 0; s < NSeg; s++ {
		u.SegEmb[s] = randEmb(r, 0.5)
	}

	adSizes := Sizes[:5] // 468x60 没有素材
	for c := 0; c < NCamp; c++ {
		cp := &Campaign{Idx: c, ID: fmt.Sprintf("c%04d", c), ADomain: fmt.Sprintf("brand%03d.example", c%120),
			Cat: IABCats[r.Intn(len(IABCats))], CPC: 0.2 + r.Float64()*2.8, BudgetUSD: 20 + r.Float64()*180, FreqCap: 3 + r.Intn(8)}
		if r.Float64() < 0.6 { // 60% 的计划只投 1~4 个地区
			cp.Regions = map[string]bool{}
			for n := 1 + r.Intn(4); len(cp.Regions) < n; {
				cp.Regions[Regions[r.Intn(len(Regions))].Code] = true
			}
		}
		switch x := r.Float64(); {
		case x < 0.2:
			cp.OS = "iOS"
		case x < 0.4:
			cp.OS = "Android"
		}
		if r.Float64() < 0.7 { // 70% 的计划要求兴趣人群
			for n := 1 + r.Intn(3); len(cp.Segs) < n; {
				cp.Segs = append(cp.Segs, skewSeg(r.Float64()))
			}
		}
		for n := 2 + r.Intn(9); len(cp.Ads) < n; {
			sz := pickSize(r, adSizes)
			ad := &Ad{Idx: len(u.Ads), Camp: cp, W: sz.W, H: sz.H, Emb: randEmb(r, 0.3), Bias: float32(r.NormFloat64() * 0.3)}
			ad.ID = fmt.Sprintf("a%05d", ad.Idx)
			cp.Ads = append(cp.Ads, ad)
			u.Ads = append(u.Ads, ad)
		}
		u.Camps = append(u.Camps, cp)
	}
	// 倒排索引：(地区, 操作系统, 尺寸) → 可以投的素材
	for _, ad := range u.Ads {
		u.SizeOK[[2]int{ad.W, ad.H}] = true
		for _, rg := range Regions {
			if ad.Camp.Regions != nil && !ad.Camp.Regions[rg.Code] {
				continue
			}
			for _, os := range []string{"iOS", "Android"} {
				if ad.Camp.OS != "" && ad.Camp.OS != os {
					continue
				}
				k := IdxKey{rg.Code, os, ad.W, ad.H}
				u.Index[k] = append(u.Index[k], ad)
			}
		}
	}
	// 精排模型：两层隐藏层的 MLP，权重随机。输出偏置 -7，让点击率落在 0.05%~0.3% 这个量级（横幅广告的常见水平）
	m := &MLP{W1: make([]float32, MLPInput*H1), W2: make([]float32, H1*H2), B3: -7}
	for i := range m.W1 {
		m.W1[i] = float32(r.NormFloat64() / math.Sqrt(MLPInput))
	}
	for i := range m.W2 {
		m.W2[i] = float32(r.NormFloat64() / math.Sqrt(H1))
	}
	for i := range m.W3 {
		m.W3[i] = float32(r.NormFloat64() / math.Sqrt(H2))
	}
	u.Model = m

	if loadProfiles {
		u.Profiles = make([][]uint8, NUsers)
		for i := range u.Profiles {
			u.Profiles[i] = UserSegments(i)
		}
		u.ResetState()
	}
	return u
}

func pickSize(r *rand.Rand, ss []Size) Size {
	tot := 0.0
	for _, s := range ss {
		tot += s.Weight
	}
	x := r.Float64() * tot
	for _, s := range ss {
		if x -= s.Weight; x < 0 {
			return s
		}
	}
	return ss[len(ss)-1]
}

// ResetState 清空预算消耗和频次计数，每一轮压测前调用，让每轮的条件一样
func (u *Universe) ResetState() {
	for _, c := range u.Camps {
		c.spentMicro.Store(0)
	}
	for i := range u.freq {
		u.freqMu[i].Lock()
		u.freq[i] = map[uint64]uint16{}
		u.freqMu[i].Unlock()
	}
}

func freqKey(user, camp int) uint64 { return uint64(user)<<16 | uint64(camp) }

func (u *Universe) Freq(user, camp int) int {
	k := freqKey(user, camp)
	sh := k % 64
	u.freqMu[sh].Lock()
	n := u.freq[sh][k]
	u.freqMu[sh].Unlock()
	return int(n)
}

func (u *Universe) AddFreq(user, camp int) int {
	k := freqKey(user, camp)
	sh := k % 64
	u.freqMu[sh].Lock()
	u.freq[sh][k]++
	n := u.freq[sh][k]
	u.freqMu[sh].Unlock()
	return int(n)
}

func (c *Campaign) SpentUSD() float64 { return float64(c.spentMicro.Load()) / 1e6 }
func (c *Campaign) Exhausted() bool   { return c.SpentUSD() >= c.BudgetUSD }

// UserEmb：用户向量 = 兴趣标签向量之和，再归一化
func (u *Universe) UserEmb(segs []uint8) (e [EmbDim]float32) {
	if len(segs) == 0 {
		return
	}
	for _, s := range segs {
		for i := range e {
			e[i] += u.SegEmb[s][i]
		}
	}
	k := float32(1 / math.Sqrt(float64(len(segs))))
	for i := range e {
		e[i] *= k
	}
	return
}

// Predict：精排模型，输入 = [用户⊙广告, 用户, 广告, 上下文]，输出点击率
func (m *MLP) Predict(user, ad *[EmbDim]float32, ctx *[CtxDim]float32) float64 {
	var x [MLPInput]float32
	for i := 0; i < EmbDim; i++ {
		x[i] = user[i] * ad[i]
		x[EmbDim+i] = user[i]
		x[2*EmbDim+i] = ad[i]
	}
	copy(x[3*EmbDim:], ctx[:])
	var h1 [H1]float32
	h1 = m.B1
	for i := 0; i < MLPInput; i++ {
		xi := x[i]
		row := m.W1[i*H1 : (i+1)*H1]
		for j := range h1 {
			h1[j] += xi * row[j]
		}
	}
	h2 := m.B2
	for i := 0; i < H1; i++ {
		v := h1[i]
		if v <= 0 {
			continue // ReLU
		}
		row := m.W2[i*H2 : (i+1)*H2]
		for j := range h2 {
			h2[j] += v * row[j]
		}
	}
	z := m.B3
	for j := 0; j < H2; j++ {
		if h2[j] > 0 {
			z += h2[j] * m.W3[j]
		}
	}
	return 1 / (1 + math.Exp(-float64(z)))
}

func dot(a, b *[EmbDim]float32) float32 {
	var s float32
	for i := range a {
		s += a[i] * b[i]
	}
	return s
}
