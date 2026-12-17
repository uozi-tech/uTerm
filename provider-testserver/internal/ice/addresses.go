package ice

import (
	"net"
	"strings"
)

// virtualPrefixes 是不该拿来打洞的网卡：虚拟机与容器的网桥、苹果设备间的点对点、VPN 隧道。
// 点对点的（utun、ipsec、gif、stf）另外由 FlagPointToPoint 认出。
var virtualPrefixes = []string{"bridge", "vmenet", "awdl", "llw", "anpi", "ap", "docker", "veth", "virbr"}

// addressFilter 给端点挑本机的候选地址：只要物理网卡上的地址；IPv4 去掉链路本地；IPv6 只要全局单播、
// 去掉 ULA 与链路本地，每块网卡只留一个（macOS 一块网卡上常有好几个临时地址）。
//
// 为什么：本机网卡多时（utun、网桥、几个 IPv6 临时地址），pion 作为主叫会先提名一对
// 「本地链路本地地址 → 对方全局 IPv6」的组合，内核换了源地址，这一对的提名请求一直等不到合格的回应，
// 要耗尽重试（约 3 秒）才换下一对。被叫一方把这些地址筛掉，同一台机器上的连通从约 2.5–3.5 秒降到 15 毫秒以内。
func addressFilter() func(net.IP) bool {
	allowed := map[string]bool{}
	ifaces, _ := net.Interfaces()
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 || virtual(iface.Name) {
			continue
		}
		addrs, _ := iface.Addrs()
		haveV6 := false
		for _, addr := range addrs {
			ipnet, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			ip := ipnet.IP
			switch {
			case ip.To4() != nil:
				if !ip.IsLinkLocalUnicast() {
					allowed[ip.String()] = true
				}
			case ip.IsGlobalUnicast() && !ip.IsPrivate() && !haveV6:
				allowed[ip.String()] = true
				haveV6 = true
			}
		}
	}
	return func(ip net.IP) bool { return allowed[ip.String()] }
}

func virtual(name string) bool {
	for _, prefix := range virtualPrefixes {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}
