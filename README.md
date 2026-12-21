<p align="center">
  <img src="docs/cage-lite.png" width="92" alt="">
</p>

<h1 align="center">Cage Lite</h1>

<p align="center">在 macOS 原生沙箱中运行 Claude Code，绑定专线，隔离多个账号。</p>

<p align="center">
  <a href="https://github.com/TestBirdAI/Cage-Lite/releases">下载</a>　·　<a href="docs/build.md">构建与安装</a>　·　<a href="docs/guide.md">使用指南</a>　·　<a href="system/README.md">系统保护模式</a>　·　<a href="CHANGELOG.md">更新日志</a>
</p>

## 快速开始

需要 macOS 14 或更高版本，并已安装原生 Claude Code。

1. **绑定专线**　连上专线 Wi-Fi，输入专线的公网 IPv4。
2. **登录 Claude**　选择或新建账号配置。邮箱登录时，把邮件链接粘贴回 Cage Lite。
3. **启动 Claude**　选择项目文件夹，或在项目目录运行 `cage-lite claude`。

## 断网保护

- **出口复检超时**　断网并保留会话，验证通过后自动恢复联网。
- **检测到 Wi-Fi 或出口 IP 变化**　立即断网并结束会话。

> 直接运行 `claude` 不会进入沙箱。如需保护它和 Claude 桌面端，请启用并验证[系统保护模式](system/README.md)（实验性，macOS 15+）。
