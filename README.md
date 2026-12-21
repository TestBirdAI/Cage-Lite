# Cage Lite

在 Mac 本机运行 Claude Code。每次启动都单独验证已绑定的 Wi-Fi 和公网 IPv4，再启动带文件和网络限制的进程。应用不启动虚拟机，不修改 Wi-Fi、系统代理、Clash 或原版 Cage。

## 系统保护模式（0.4，实验性）

应用左侧选择「系统保护模式」。macOS 必须先批准带有效签名的扩展和网络过滤配置。没有扩展时，按钮将禁用。开启后重新启动目标客户端。只有扩展报告过滤器在线、出口验证通过，并在客户端实际联网时能看到对应的连接计数，才能验证相应路径。尚未做此验证时，请继续用沙箱启动。

系统保护模式只处理受支持的本机出站网络，不会将桌面端数据或直接运行的 CLI 放进独立账号目录。它不处理云端任务、第三方浏览器、未归属于 Claude 的工具和虚拟机流量。激活前已存在的连接不保证接管。系统 DNS 查询可能在代理收到连接前发生。扩展停用、崩溃或被操作系统移除后的行为仍需真机验收。实现、构建、测试和停用步骤见[开发说明](system/README.md)。

## 使用

1. 打开「应用程序」中的 **Cage Lite**。首次用「绑定专线」输入事先确认的公网 IPv4。已绑定时无需重复操作。
2. 选一个账号配置。点 **登录 Claude**，核对弹窗中的实测出口后点 **继续登录**。使用邮箱时，请右键复制邮件中登录按钮的链接，回原窗口点 **粘贴邮件链接**。邮件页跳到 Claude 授权地址时，应用会切回原登录页。如果仍看到第二个授权页，请点「返回登录页」。若显示邮箱验证码，记下后返回填入原网页。确认授权后，复制网页显示的完整 Claude Code 授权码，点 **粘贴并提交授权码**，也可以手动输入后按回车。完成后点「登录状态」核对。遇到网页登录限制可关闭重试，勿把授权链接交给未受保护的浏览器。
3. 选一个可信的项目文件夹，点 **启动 Claude**。退出后可点「继续上次会话」。左侧的「检查运行环境」会通过沙箱访问探测页并显示本机 Claude 版本，不发送对话。
4. 发现 Wi-Fi 不匹配时，应用会拒绝启动。回到原专线后点击左侧刷新，再启动新会话。已中断的进程不会自动恢复。

应用和命令行使用同一份绑定和配置。只有启用并验证了系统扩展，才可能覆盖直接运行的 `claude`。沙箱版仅管控从 Cage Lite 启动的进程。命令行示例需要在具体项目目录中运行。

```sh
cage-lite doctor
cage-lite claude
cage-lite claude -c
cage-lite --profile work claude auth status
cage-lite --profile work --project "$PWD" claude
```

终端中的 `cage-lite claude auth login` 会输出授权链接。建议用应用的「登录 Claude」，它会在临时 WebKit 窗口中先核对出口。应用内终端不会把链接自动交给系统浏览器。配置菜单支持退出当前账号。

### 邮箱登录

- 请在 Cage Lite 内发起登录，保留原窗口。邮件里直接点击链接通常会打开系统浏览器，无法沿用 Cage Lite 的专线保护。不要把含有一次性凭据的地址发给他人。
- 只有点击「粘贴邮件链接」时才读取剪贴板。验证页共用原登录页的临时网站数据和代理，在重新验证出口后打开 Claude 官方 HTTPS 验证链接。不解包第三方跟踪链接，不向命令行传递邮件网址。应用不会替你清空系统剪贴板，使用后可复制其他文本覆盖。邮件服务自身的预览和安全扫描不在保护范围内。
- 如果已经在其他窗口发起登录，可在「登录 Claude」的出口确认页直接点「粘贴邮件链接」。这会创建独立的临时会话。如果 Claude 显示邮箱验证码，请填回最初申请邮件的窗口。此方式不接管原窗口、桌面客户端的浏览器跳转或之前已发出的请求，无法保证所有客户端都能完成回调。
- 需要全程走专线时，请从 Cage Lite 的「继续登录」开始。链接失效或页面拒绝内嵌登录时，请重新申请邮件，勿转交系统浏览器。关闭窗口会结束此次网页会话。

## 本机数据与限制

- 本机安装原生 Claude Code。按顺序查找 `~/.local/bin/claude`、`/opt/homebrew/bin/claude` 和 `/usr/local/bin/claude`。应用不自带 Claude，不在沙箱内更新。用原安装方式升级后再运行 `cage-lite doctor`。
- 绑定文件位于 `~/Library/Application Support/com.testbird.cagelite/binding.json`。只在两次 HTTPS 探测都符合预期时创建，不覆盖其他绑定。文件内保存网卡、Wi-Fi 配置标识的摘要、网关和公网 IPv4。界面显示的绑定值并不代表此刻的实测地址。
- 每个配置使用独立的 `profiles/<名称>/home`，含 `.claude` 和临时目录。不会导入宿主机 Claude 登录信息、SSH 凭据或外部 API 密钥。请勿分享或打包这个目录。聊天和命令可能读取项目里已有的敏感文件。登录和账号状态检查使用独立的工作目录。
- 沙箱允许读写整个授权项目和当前配置，允许读取选定的系统工具和开发环境。请只选可信项目，并自行做好版本管理。其他工具若需要外部目录、全局 Git 配置、SSH、局域网、Docker socket 或本机开发端口，可能运行失败。此隔离不能替代独立虚拟机，也无法隔离同一 macOS 用户下的恶意宿主进程。
- 原生沙箱依赖 macOS 已弃用的 `sandbox-exec`。系统升级后如果自检失败，应用会拒绝启动。登录窗口是使用临时数据和专用代理的 WebKit 进程，与 Claude 的进程沙箱分开运行。第三方登录提供方可能限制嵌入式登录。

## 网络与断网保护

[启动器](core/internal/launcher/launcher.go)通过[应用代理](core/internal/live/relay.go)连接公网 TCP 443，要求每次会话的随机凭据。启动前验证 Wi-Fi、网关、两个固定 Cloudflare 端点和沙箱内的 HTTPS 实测地址，并检查父子进程的直连限制。登录页另行确认出口并禁用代理失败后的回退。

[专线拨号](core/internal/line/wifi_darwin.go)固定源 IPv4 和网卡，域名通过同一网卡上的 [Cloudflare DNS over HTTPS](https://developers.cloudflare.com/1.1.1.1/encryption/dns-over-https/make-api-requests/dns-json/) 查询。应用不修改系统路由。Claude 仅允许连到本次本机代理，允许回环监听用于授权回调。代理不解密 HTTPS。仅允许公网 IPv4，局域网、IPv6、UDP 直连和任意其他代理端口会被拒绝。

[会话监控](core/internal/live/protected.go)每 200 毫秒检查本地链路，每 5 秒发起一次公网出口检测。单次探测超时为 6 秒。发现 Wi-Fi、网关、连接标识或公网出口变化时，立即关闭代理已登记的连接、拒绝新请求并结束当前沙箱会话。探测间隔、超时和系统调度都会造成延迟。VPN 若只接管特定目的地，探测结果可能无法反映到其他目的地的路径，不能保证异常发生到检测之间零流量外泄。

**复检超时怎么办？** 启动仍要求两个探测节点都通过。运行期间若无法确认出口，Lite 会立即断开旧连接、拒绝新连接，保留 Claude 进程，并通过同一 Wi-Fi 的备用节点复检。两个节点都不可用时，保持断网，每隔 5 秒交替重试。只有原 Wi-Fi 和网关仍匹配且重新测得绑定 IP 才恢复联网，之后使用刚验证通过的节点继续监测。已中断的请求可能需要重试。若确认出口不符或 Wi-Fi 变化，本次会话不能自动解锁。

| 功能 | 命令 | 检查内容 |
| --- | --- | --- |
| 读取本地绑定 | `cage-lite line-info` | Wi-Fi 和网关是否匹配，不访问公网 |
| 检测专线 | `cage-lite verify-line` | 仅用无账号的测试沙箱验证 HTTPS 和长连接复用 |
| 持续检测 | `cage-lite watch` | 持续核对沙箱出口，用 Ctrl+C 停止 |
| 实测断网 | `cage-lite drill` | 一条无账号的探测请求走系统默认出口，检查断开旧连接、拒绝 3 次新建、复检前保持关闭和恢复 |
| 离线演练 | `cage-lite selftest` | 用合成数据验证 Wi-Fi、网关、出口 IP 变化和缺少检测结果 |

实测断网需要默认出口与专线出口不同。它只针对独立测试进程，不改业务代理路由。切断时间从收到不符的 IP 起算。探测使用 [Cloudflare trace](https://developers.cloudflare.com/fundamentals/reference/cdn-cgi-endpoint/)，其可见探测来源 IP。

## 开发与安装

沙箱版需要 macOS 14 或以上，系统扩展目标要求 macOS 15 或以上。普通构建为本地临时签名版，未做 Apple 公证。构建需要 Swift 6.2 以上、macOS SDK、Go 1.23 以上和 cgo。首次构建会按 `app/Package.resolved` 获取 SwiftTerm 等依赖。

```sh
make verify    # 竞态检测、静态检查、沙箱测试、打包、签名验证、离线自测
make install   # 安装到 /Applications，并在 ~/.local/bin 建立 cage-lite 软链接
make package   # 生成 build/Cage-Lite-macOS-架构.zip
```

安装程序不改 shell 配置。升级前退出 Cage Lite 和命令行会话。手动移除应用和命令软链接后，绑定与配置仍会保留。开发时可用 `make run` 打开构建目录中的版本。

本机已安装 Claude Code 时，可在 core 目录用 `CAGELITE_CLIENT_TEST=1 go test -race -count=1 ./internal/launcher` 离线检查真实客户端版本和空白配置的登录状态。

在已绑定专线上，可额外运行下述测试。它通过真实应用代理建立 TLS 连接，只替换下一次监控的观测结果，使用无账号的 sleep 子进程，不改变系统网络。

```sh
cd core
CAGELITE_LIVE_TEST=1 go test -race -count=1 -run TestLiveApplicationExitChange ./internal/live
```

Wi-Fi 状态读取改编自 TestBirdAI/Claude-Cage，见 [LICENSE.Claude-Cage](LICENSE.Claude-Cage)。内置终端使用 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)，第三方许可文件随应用打包。
