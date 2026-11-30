# 打包 iOS 安装包（IPA）

**本机是 Windows，没有 Xcode / iOS SDK，无法在此编译。** 生成 IPA 必须在 macOS + Xcode 15+ 上执行。

## 两种做法

### A. 用 Xcode（最简单）
1. 在 Mac 上打开 `ProxyServer/ProxyServer.xcodeproj`
2. Signing & Capabilities → Team 选择你的 Apple ID（个人免费账号即可 ad-hoc 自签）
3. 目标选「Any iOS Device (arm64)」，菜单 Product → Archive
4. Archive 完成后 Distribute App → Ad Hoc → 导出 `.ipa`

### B. 命令行（脚本一键出包）
把整个 `iosproxy` 目录拷到 Mac 上，然后：

```bash
cd iosproxy
export DEVELOPMENT_TEAM=你的TEAMID   # 例如 ABCDE12345
chmod +x build-ipa.sh
./build-ipa.sh
```

产物：`iosproxy/ProxyServer.ipa`（ad-hoc 签名，可用 AltStore / Sideloadly / Xcode 设备管理器安装到 iPhone）。

## 签名说明
- 免费 Apple ID 可 ad-hoc 自签，7 天有效，需定期重签。
- 无签名 / 无开发者账号时，Xcode 也能生成模拟器 `.app`，但那不能装到真机。
- `UIBackgroundModes` 里的 `voip` 用于保真后台；App Store 审核会严格审查，自签安装不受影响。

## 关于本机
Windows 上的 `xcodebuild` / `swiftc` 都不存在（已实测），且未发现可达的 Mac 或 CI 凭证——
因此本目录下**没有**伪造的 IPA 文件，只有可复现的真实构建脚本。
