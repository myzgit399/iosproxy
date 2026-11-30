// =============================================================
// 代理自动配置文件 (PAC, Proxy Auto-Configuration)
// 用途：客户端据此决定是否走 iOS 代理服务器
// 使用前把 PROXY_HOST / PROXY_PORT 改成 iPhone 的实际 IP 与端口
// 注意：该代理是 HTTP 代理，只能用 PROXY，不能写 SOCKS / SOCKS5
// =============================================================

var PROXY_HOST = "PHONE_IP";        // iPhone 在局域网中的 IP（应用界面会显示）
var PROXY_PORT = "8888";            // 代理端口，默认 8888
var PROXY = "PROXY " + PROXY_HOST + ":" + PROXY_PORT;

function FindProxyForURL(url, host) {

    // 1) 主机名不带点（内网短名，如 nas / router）直连
    if (isPlainHostName(host)) {
        return "DIRECT";
    }

    // 2) 本机 / 回环地址直连
    if (host === "localhost" || host === "127.0.0.1" || host === "[::1]") {
        return "DIRECT";
    }
    if (isInNet(host, "127.0.0.0", "255.0.0.0")) {
        return "DIRECT";
    }

    // 3) 局域网私有网段直连（避免把内网流量绕到手机上）
    if (isInNet(host, "192.168.0.0", "255.255.0.0") ||
        isInNet(host, "10.0.0.0", "255.0.0.0") ||
        isInNet(host, "172.16.0.0", "255.240.0.0") ||
        isInNet(host, "169.254.0.0", "255.255.0.0")) {
        return "DIRECT";
    }

    // 4) 其余全部走代理（HTTP 明文请求会被转发，HTTPS 会走 CONNECT 隧道）
    return PROXY;

    // 备选写法（代理不可用时直连作为兜底）：
    // return PROXY + "; DIRECT";
}
