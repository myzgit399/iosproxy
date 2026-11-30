#!/usr/bin/env python3
"""Prepare docs/ for an AltStore Classic Source: copy the IPA + icon and generate apps.json."""
import os
import shutil
import zipfile
import plistlib
import json

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ipa = os.path.join(root, "ProxyServer.ipa")
icon = os.path.join(root, "ProxyServer/ProxyServer/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
docs = os.path.join(root, "docs")
os.makedirs(docs, exist_ok=True)

assert os.path.exists(ipa), "IPA missing"
assert os.path.exists(icon), "icon missing"
z = zipfile.ZipFile(ipa)
assert z.testzip() is None, "bad zip"
info = plistlib.loads(z.read("Payload/ProxyServer.app/Info.plist"))
size = os.path.getsize(ipa)
bundle = info["CFBundleIdentifier"]
ver = info["CFBundleShortVersionString"]
build = info["CFBundleVersion"]
minos = info["MinimumOSVersion"]
priv = {k: v for k, v in info.items() if "UsageDescription" in k}
print("bundle", bundle, "ver", ver, "build", build, "minos", minos, "size", size)
print("privacy", priv)

shutil.copy2(ipa, os.path.join(docs, "ProxyServer.ipa"))
shutil.copy2(icon, os.path.join(docs, "icon.png"))

base = "https://raw.githubusercontent.com/myzgit399/iosproxy/main/docs"
source = {
    "name": "zw's Proxy",
    "subtitle": "iOS 局域网 HTTP/HTTPS 代理",
    "description": "把 iPhone 变成局域网 HTTP/HTTPS 代理服务器：端口可配置、CONNECT 隧道、LAN 访问开关。",
    "iconURL": base + "/icon.png",
    "website": "https://github.com/myzgit399/iosproxy",
    "tintColor": "#5B6EF5",
    "apps": [
        {
            "name": "ProxyServer",
            "bundleIdentifier": bundle,
            "developerName": "zw",
            "subtitle": "iPhone 变成局域网代理服务器",
            "localizedDescription": "HTTP/HTTPS 转发、CONNECT 隧道、端口与 LAN 访问可配置，无日志。",
            "iconURL": base + "/icon.png",
            "category": "utilities",
            "versions": [
                {
                    "version": ver,
                    "buildVersion": build,
                    "date": "2026-11-30",
                    "localizedDescription": "首个版本：修正连接启动、数据缓冲、端口绑定与连接关闭。",
                    "downloadURL": base + "/ProxyServer.ipa",
                    "size": size,
                    "minOSVersion": minos,
                }
            ],
            "appPermissions": {
                "entitlements": [],
                "privacy": priv,
            },
        }
    ],
}
with open(os.path.join(docs, "apps.json"), "w", encoding="utf-8") as f:
    json.dump(source, f, ensure_ascii=False, indent=2)

index = """<!doctype html>
<html lang="zh"><head><meta charset="utf-8"><title>ProxyServer AltStore Source</title></head>
<body><h2>ProxyServer AltStore Source</h2>
<p>在 AltStore - Settings - Sources - Add Source 添加：</p>
<pre>https://raw.githubusercontent.com/myzgit399/iosproxy/main/docs/apps.json</pre>
<p>或打开 <a href="altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fmyzgit399%2Fiosproxy%2Fmain%2Fdocs%2Fapps.json">Add Source 链接</a>。</p>
<p>IPA 直接下载：<a href="ProxyServer.ipa">ProxyServer.ipa</a></p></body></html>
"""
with open(os.path.join(docs, "index.html"), "w", encoding="utf-8") as f:
    f.write(index)

for n in sorted(os.listdir(docs)):
    p = os.path.join(docs, n)
    print(n, os.path.getsize(p))
