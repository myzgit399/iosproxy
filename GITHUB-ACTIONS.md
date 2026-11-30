# 通过 GitHub Actions 云端编译 IPA

本机是 Windows 无法运行 Xcode；用 GitHub 免费的 macOS runner 编译，产物是未签名 IPA，
下载后用 AltStore / Sideloadly / 爱思助手等用你自己的 Apple ID 自签安装到 iPhone。

## 你需要提供的东西（不要发到聊天里，自己本地操作）
1. 一个 GitHub 账号（已有）。
2. 一个 Personal Access Token（PAT），权限勾选 `repo`（全部）和 `workflow`。
   生成地址：https://github.com/settings/tokens (Fine-grained token 需给 Contents=read/write, Actions=read/write)
3. 一个用来放代码的空仓库（比如叫 `iosproxy`，**Private 也可以**，PAT 可用）。

## 方式一：我帮你推（你把 Token 临时给我）
把 token 和仓库 URL 发我，我执行：

```bash
cd iosproxy
git init -b main
git add -A && git commit -m "iOS proxy port"
git remote add origin https://<TOKEN>@github.com/<你的用户名>/iosproxy.git
git push -u origin main
```

推送后 Actions 自动触发（workflow 在 `.github/workflows/build-ipa.yml`），
约 3–8 分钟后在 Actions 页面下载 `ProxyServer-ipa` artifact，里面就是 `ProxyServer.ipa`。

## 方式二：你自己推（Token 不暴露）
在本机 PowerShell 里执行（把占位符替换成你自己的）：

```powershell
cd C:\Users\z7203\grok\iosproxy
git init -b main
git add -A
git commit -m "iOS proxy port"
git remote add origin https://<TOKEN>@github.com/<USERNAME>/iosproxy.git
git push -u origin main
```

然后打开 `https://github.com/<USERNAME>/iosproxy/actions`，等构建变绿，
点进那次运行，在页面底部 Artifacts 下载 `ProxyServer-ipa`。

## 安全提示
- Token 用完后立刻去 https://github.com/settings/tokens 删除。
- 仓库设 Private 更安全；PAT 记得只给需要的权限。
- 别人拿到 IPA 也需要用自己的 Apple ID 签名才能在真机安装。
