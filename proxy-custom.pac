// =============================================================
// 代理自动配置文件 (PAC)
// 规则：百度系 —— 直连(DIRECT)     财联社 —— 走代理(PROXY)
// 使用前把 PROXY_HOST / PROXY_PORT 改成 iPhone 代理的实际 IP 与端口
// 注意：本代理是 HTTP 代理，只能写 PROXY，不支持 SOCKS / SOCKS5
// =============================================================

var PROXY_HOST = "PHONE_IP";        // iPhone 代理的 IP（应用首页会显示）
var PROXY_PORT = "8888";            // iPhone 代理的端口
var PROXY = "PROXY " + PROXY_HOST + ":" + PROXY_PORT;

// ---------- 域名集合 ----------

// 百度系：主站 + 产品子域 + 静态资源域，全部直连
function isBaidu(host) {
    return dnsDomainIs(host, "baidu.com") ||
           dnsDomainIs(host, "baidu.com.cn") ||
           dnsDomainIs(host, "baidu.cn") ||
           dnsDomainIs(host, "bdstatic.com") ||
           dnsDomainIs(host, "bdimg.com") ||
           dnsDomainIs(host, "baidupcs.com") ||
           dnsDomainIs(host, "bdydns.com") ||
           dnsDomainIs(host, "bcebos.com");
}

// 财联社：主域与全部子域均走代理
function isCaiLianShe(host) {
    return dnsDomainIs(host, "cls.cn");
}

function FindProxyForURL(url, host) {

    // 1) 本机与回环直连
    if (host === "localhost" || host === "127.0.0.1" || host === "[::1]") {
        return "DIRECT";
    }
    if (isInNet(host, "127.0.0.0", "255.0.0.0")) {
        return "DIRECT";
    }

    // 2) 内网私有网段直连
    if (isInNet(host, "192.168.0.0", "255.255.0.0") ||
        isInNet(host, "10.0.0.0", "255.0.0.0") ||
        isInNet(host, "172.16.0.0", "255.240.0.0") ||
        isInNet(host, "169.254.0.0", "255.255.0.0")) {
        return "DIRECT";
    }

    // 3) 百度系 —— 不走代理
    if (isBaidu(host)) {
        return "DIRECT";
    }

    // 4) 财联社 —— 走代理
    if (isCaiLianShe(host)) {
        return PROXY;
    }

    // 5) 其余站点：全部直连
    return "DIRECT";
}
