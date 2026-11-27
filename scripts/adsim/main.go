// adsim：模拟广告竞价的端到端流程。
//
//	adsim bidder [-mode naive|optimized] [-maxinflight N] [-public URL]   竞价服务（DSP）
//	adsim adx once [-want bid|原因]                                       发一个请求，打印完整流程
//	adsim adx load [-qps 500,1000,...] [-dur 20]                          压测
//
// 编译：CGO_ENABLED=0 go build -o adsim .
package main

import (
	"fmt"
	"os"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "用法：adsim bidder|adx ...")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "bidder":
		runBidder(os.Args[2:])
	case "adx":
		runADX(os.Args[2:])
	default:
		fmt.Fprintln(os.Stderr, "未知命令", os.Args[1])
		os.Exit(2)
	}
}
