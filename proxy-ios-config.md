# iOS 客户端配置代理

iPhone 上的「设置 → 无线局域网 → 当前 Wi-Fi → 代理」提供三种方式：

## 1. 手动（Manual）
- 服务器：iPhone 的局域网 IP（或另一台运行代理的 iPhone 的 IP）
- 端口：`8888`（与 App 内设置一致）
- 鉴权：关闭

## 2. 自动（Auto）
- URL：`http://<PAC_HOST>:8080/proxy-custom.pac`
- 先用 `python3 serve-pac.py 8080` 在局域网起 PAC 服务
- 使用前把 PAC 文件里的 `PHONE_IP` 改成实际代理 IP
- iOS 要求 PAC 的 MIME 为 `application/x-ns-proxy-autoconfig`，`serve-pac.py` 已处理

## 3. 关闭（Off）
不经过代理。

> 注意：iOS 的「代理」设置只影响 Safari / 使用系统网络栈的 App；
> 部分 App 使用自己的网络库，可能不读取系统代理。此时可在 App 内或
> 借助 PAC 自行处理。

## 验证

```bash
# HTTP
curl -x http://<iPhone-IP>:8888 -o /dev/null -w "%{http_code}\n" http://example.com
# HTTPS（CONNECT 隧道，出现 200 Connection Established 即正常）
curl -x http://<iPhone-IP>:8888 https://www.baidu.com -v
```
