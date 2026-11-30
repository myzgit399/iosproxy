# iOS 代理服务器（ProxyServer）

Android 版 `myzgit399/apk_proxy` 的 iOS 移植版：**功能完全复制**。
iPhone 本身就是一台 HTTP/HTTPS 代理服务器，同一局域网内的设备把代理指向它即可上网。

## 功能（与 Android 版一一对应）

| Android 原版 | iOS 版实现 |
| --- | --- |
| 监听指定端口（默认 8888，1024–65535） | `NWListener` + `NWEndpoint.Port`，同样的端口校验 |
| HTTP 转发：重写请求行、去逐跳首部、转发 body（Content-Length / chunked） | `HTTPProxyServer.forward` / `forwardBody` / `copyChunks`，逐跳首部集合完全一致 |
| HTTPS `CONNECT host:443` 双向隧道，不解密 | `handleConnect` + `tunnel`（pump 双向裸字节转发） |
| 前台 Service + 常驻通知（通知栏可停止） | `ProxyService`：后台任务保活 + 常驻本地通知（带「停止代理」动作） |
| 界面显示运行状态 / 代理地址 / 活动连接数 | SwiftUI `ContentView` + `ProxyState`，字段一致 |
| 隐私：不打印 / 不保存 / 不上传日志 | 代码中无任何访问记录或日志输出 |
| 只监听 `127.0.0.1` 或 `0.0.0.0` | `allowLan` 开关切换 loopback / any 绑定 |
| Android 13 通知权限 | iOS 通过 `UNUserNotificationCenter` 请求通知权限 |
| `SharedPreferences` 持久化配置 | `UserDefaults` 保存端口与 allowLan |
| `proxy.pac` / `proxy-custom.pac` / `serve-pac.py` | 原样保留并适配文案 |
| Windows 客户端脚本 | 替换为 `proxy-ios-config.md`（iOS 客户端设置说明） |

## 目录结构

```
iosproxy/
├── ProxyServer/
│   ├── ProxyServer.xcodeproj/project.pbxproj
│   └── ProxyServer/
│       ├── ProxyServerApp.swift   入口
│       ├── ContentView.swift      界面
│       ├── AppDelegate.swift      场景配置
│       ├── ProxyService.swift     生命周期 / 后台保活 / 本地通知 / 配置持久化
│       ├── HTTPProxyServer.swift  代理核心（accept、HTTP 转发、CONNECT 隧道）
│       ├── ConnectionReader.swift 基于 NWConnection 的顺序读取器
│       ├── ProxyState.swift       状态中心（主线程分发）
│       ├── NetUtils.swift         本机 IPv4 获取
│       ├── HeaderBag.swift        请求头解析（首值优先 / Cookie 合并）
│       ├── ProxyError.swift       内部错误
│       ├── HTTPBytes.swift        ISO-8859-1 线格式编码
│       ├── Assets.xcassets        图标与主题色
│       └── Info.plist             后台模式、ATS、通知
├── proxy.pac                  通用 PAC
├── proxy-custom.pac           百度直连 / 财联社走代理
├── serve-pac.py               PAC 局域网服务器
└── proxy-ios-config.md        iOS 客户端配置说明
```

## 构建

环境：macOS + Xcode 15+（iOS 16+ SDK），无需第三方依赖。

1. 用 Xcode 打开 `ProxyServer/ProxyServer.xcodeproj`
2. 选择目标设备或模拟器，`Cmd+R` 运行
3. Release 版签名需在 Signing & Capabilities 里配置自己的 Team

命令行构建（可选）：

```bash
cd ProxyServer
xcodebuild -project ProxyServer.xcodeproj -scheme ProxyServer \
  -sdk iphonesimulator -configuration Debug build
```

## 使用

1. 打开 App，设置端口（默认 8888），需要给其他设备用时打开「允许局域网设备连接」。
2. 点「启动代理」，首次会请求通知权限。
3. 客户端配置代理（见 `proxy-ios-config.md`）：
   - 局域网设备：`http://<iPhone-IP>:8888`
   - 本机其他 App：`127.0.0.1:8888`

## 已知限制（与 Android 版一致）

- 只做转发，不缓存、不改内容、不解密 HTTPS（无 MITM）
- 不支持 SOCKS5，不支持代理鉴权
- 与源站使用短连接（`Connection: close`），不支持连接复用
- iOS 后台保活依赖 `voip`/`continuous` 后台模式，长时间后台可能被系统限制；
  与 Android 厂商省电策略类似，无法保证 100% 常驻
- iOS 的代理设置只影响使用系统网络栈的 App，部分 App 自带网络库可能不读取系统代理
