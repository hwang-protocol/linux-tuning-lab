package main

// OpenRTB 2.6 的一个子集：只保留横幅广告竞价用得到的字段。
// 字段名和含义与规范一致，见 https://github.com/InteractiveAdvertisingBureau/openrtb2.x

type BidRequest struct {
	ID     string   `json:"id"`             // 本次竞价的唯一 ID，由 ADX 生成
	Imp    []Imp    `json:"imp"`            // 广告位（本模拟每个请求 1 个）
	Site   *Site    `json:"site,omitempty"` // 网页流量填 site
	App    *App     `json:"app,omitempty"`  // App 流量填 app
	Device Device   `json:"device"`
	User   User     `json:"user"`
	AT     int      `json:"at"`             // 竞价类型：1 第一价，2 第二价
	TMax   int      `json:"tmax"`           // ADX 最多等多少毫秒，超时的出价直接作废
	Cur    []string `json:"cur"`            // 允许的币种
	BCat   []string `json:"bcat,omitempty"` // 媒体屏蔽的广告类目（IAB 分类）
	BAdv   []string `json:"badv,omitempty"` // 媒体屏蔽的广告主域名
	Source Source   `json:"source"`
	Regs   Regs     `json:"regs"`
}

type Imp struct {
	ID          string  `json:"id"`
	TagID       string  `json:"tagid"` // 媒体侧的广告位 ID
	Banner      *Banner `json:"banner,omitempty"`
	Instl       int     `json:"instl"`       // 1 = 插屏
	BidFloor    float64 `json:"bidfloor"`    // 底价，单位是每千次展示的价格（CPM）
	BidFloorCur string  `json:"bidfloorcur"` // 底价币种
	Secure      int     `json:"secure"`      // 1 = 素材必须是 https
}

type Banner struct {
	W      int      `json:"w"`
	H      int      `json:"h"`
	Format []Format `json:"format,omitempty"`
	Pos    int      `json:"pos"` // 1 首屏，3 非首屏……
}

type Format struct {
	W int `json:"w"`
	H int `json:"h"`
}

type Publisher struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type App struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	Bundle    string    `json:"bundle"`
	StoreURL  string    `json:"storeurl"`
	Cat       []string  `json:"cat"`
	Publisher Publisher `json:"publisher"`
}

type Site struct {
	ID        string    `json:"id"`
	Domain    string    `json:"domain"`
	Page      string    `json:"page"`
	Cat       []string  `json:"cat"`
	Publisher Publisher `json:"publisher"`
}

type Geo struct {
	Country string  `json:"country"` // ISO-3166-1 alpha-3
	Region  string  `json:"region"`  // ISO-3166-2 的地区码
	City    string  `json:"city"`
	Lat     float64 `json:"lat"`
	Lon     float64 `json:"lon"`
	Type    int     `json:"type"` // 1 GPS，2 IP 推断
}

type Device struct {
	UA             string `json:"ua"`
	IP             string `json:"ip"`
	Geo            Geo    `json:"geo"`
	DeviceType     int    `json:"devicetype"` // 1 手机/平板，4 手机，5 平板
	Make           string `json:"make"`
	Model          string `json:"model"`
	OS             string `json:"os"`
	OSV            string `json:"osv"`
	IFA            string `json:"ifa,omitempty"`  // 广告标识（IDFA / GAID），用户限制追踪时为空
	Lmt            int    `json:"lmt"`            // 1 = 用户限制了广告追踪
	ConnectionType int    `json:"connectiontype"` // 2 WiFi，6 4G，7 5G
	Language       string `json:"language"`
}

type Segment struct {
	ID string `json:"id"`
}

type Data struct {
	ID      string    `json:"id"`
	Name    string    `json:"name"`
	Segment []Segment `json:"segment"`
}

type User struct {
	ID       string `json:"id,omitempty"`       // ADX 自己的用户 ID
	BuyerUID string `json:"buyeruid,omitempty"` // 通过 cookie 同步映射过来的、竞价方（DSP）自己的用户 ID
	YOB      int    `json:"yob,omitempty"`
	Gender   string `json:"gender,omitempty"`
	Data     []Data `json:"data,omitempty"` // ADX 提供的人群标签
}

type Source struct {
	TID string `json:"tid"` // 交易 ID，整条供应链共用
}

type Regs struct {
	COPPA int `json:"coppa"`
	GDPR  int `json:"gdpr"`
}

type BidResponse struct {
	ID      string    `json:"id"` // 等于请求的 id
	BidID   string    `json:"bidid,omitempty"`
	SeatBid []SeatBid `json:"seatbid,omitempty"`
	Cur     string    `json:"cur,omitempty"`
	NBR     *int      `json:"nbr,omitempty"` // 不出价的原因码（只在调试模式下返回 200 + nbr）
	Ext     *RespExt  `json:"ext,omitempty"`
}

type SeatBid struct {
	Seat string `json:"seat"`
	Bid  []Bid  `json:"bid"`
}

type Bid struct {
	ID      string   `json:"id"`
	ImpID   string   `json:"impid"`
	Price   float64  `json:"price"` // 出价，CPM
	AdID    string   `json:"adid"`
	NURL    string   `json:"nurl"` // 赢了以后 ADX 回调的地址，${AUCTION_PRICE} 会被替换成成交价
	BURL    string   `json:"burl"` // 计费回调（素材真正展示后）
	AdM     string   `json:"adm"`  // 素材 HTML，里面带曝光像素和点击链接
	ADomain []string `json:"adomain"`
	CID     string   `json:"cid"`  // 广告计划（campaign）ID
	CrID    string   `json:"crid"` // 素材 ID
	Cat     []string `json:"cat"`
	W       int      `json:"w"`
	H       int      `json:"h"`
}

type RespExt struct {
	Debug *Trace `json:"debug"`
}

// Trace 是调试模式下返回的处理过程，用来看一个请求在竞价服务里的每一步
type Trace struct {
	Mode   string       `json:"mode"`
	Stages []StageTrace `json:"stages"`
	Top    []TopAd      `json:"top,omitempty"`
	Result string       `json:"result"`
}

type StageTrace struct {
	Name string  `json:"name"`
	Us   float64 `json:"us"`
	Note string  `json:"note"`
}

type TopAd struct {
	Ad       string  `json:"ad"`
	Campaign string  `json:"campaign"`
	Coarse   float64 `json:"coarse_score"`
	PCTR     float64 `json:"pctr"`
	CPC      float64 `json:"cpc_usd"`
	ECPM     float64 `json:"ecpm_usd"`
	Bid      float64 `json:"bid_cpm_usd"`
}
