# 构建与安装

沙箱版需要 macOS 14 或以上，系统扩展目标要求 macOS 15 或以上。普通构建为本地临时签名版，未做 Apple 公证。构建需要 Swift 6.2 以上、macOS SDK、Go 1.23 以上和 cgo。首次构建会按 `app/Package.resolved` 获取 SwiftTerm 等依赖。

```sh
make verify    # 竞态检测、静态检查、沙箱测试、打包、签名验证、离线自测
make install   # 安装到 /Applications，并在 ~/.local/bin 建立 cage-lite 软链接
make package   # 生成 build/Cage-Lite-macOS-架构.zip
```

普通构建仅含沙箱。如需系统扩展，请按[系统保护模式](../system/README.md)构建签名版。

安装程序不改 shell 配置。升级前退出 Cage Lite 和命令行会话。手动移除应用和命令软链接后，绑定与配置仍会保留。开发时可用 `make run` 打开构建目录中的版本。

## 验证

本机已安装 Claude Code 时，可在 core 目录用 `CAGELITE_CLIENT_TEST=1 go test -race -count=1 ./internal/launcher` 离线检查真实客户端版本和空白配置的登录状态。

在已绑定专线上，可额外运行下述测试。它通过真实应用代理建立 TLS 连接，只替换下一次监控的观测结果，使用无账号的 sleep 子进程，不改变系统网络。

```sh
cd core
CAGELITE_LIVE_TEST=1 go test -race -count=1 -run TestLiveApplicationExitChange ./internal/live
```

## 致谢

Wi-Fi 状态读取改编自 TestBirdAI/Claude-Cage，见 [LICENSE.Claude-Cage](../LICENSE.Claude-Cage)。内置终端使用 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)，第三方许可文件随应用打包。

## 发布

[Release 工作流](https://github.com/TestBirdAI/Cage-Lite/actions/workflows/release.yml) 生成 Apple 芯片沙箱版，使用临时签名，未公证，不含系统扩展。

- **正式版**　推送 `v1.2.3` 或 `1.2.3` 格式的标签。应用版本取自标签。优先使用 [更新日志](../CHANGELOG.md) 的 `## [1.2.3]` 章节，缺失时按提交记录生成并写回 `main`。
- **预发布**　普通提交不触发构建。选择 **Run workflow** 或执行 `gh workflow run release.yml --ref main`。每次更新同一个 [preview](https://github.com/TestBirdAI/Cage-Lite/releases/tag/preview)，保留所有正式版。
