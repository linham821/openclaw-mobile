# OpenClaw Mobile（iOS）

通过 Tailscale 内网直连 Mac 上 OpenClaw 网关的原生 iPhone 客户端：流式聊天、文件上传、参数配置、Passkey 无密码登录。

- 语言 / UI：Swift 5.9、SwiftUI（iOS 17+）
- 传输：Tailscale（内嵌 libtailscale，应用内全流量走 tailnet；可回退系统隧道）+ HTTP/SSE
- 认证：Passkey（WebAuthn / Secure Enclave）+ Keychain；兜底为 Face ID / 设备密码
- 伴生服务：`server/bridge`（Node.js），负责 WebAuthn 校验、网关令牌下发、文件中转

## 快速开始

```bash
# 1) 生成 Xcode 工程（已附带 OpenClawMobile.xcodeproj，改动 project.yml 后需重新生成）
cd OpenClawMobile
xcodegen generate            # 或使用分发包里的 xcodegen 二进制

# 2) 启动伴生 Bridge（建议常驻，见 docs/ARCHITECTURE.md「部署」）
cd server/bridge && npm install && node server.mjs

# 3) 冒烟测试（验证网关与 Bridge 契约，不依赖 App）
cd ../.. && chmod +x Scripts/*.sh && ./Scripts/smoke-test.sh
```

打开 `OpenClawMobile.xcodeproj`，设置 Team 与 Bundle ID 后运行到真机：

1. 首次进入登录页，点「使用网关令牌登录」，粘贴 `~/.openclaw/openclaw.json` 里的 `gateway.auth.token`
2. 左上角状态胶囊 → 设置 → 测试连接，确认「网关可达」
3. 回到聊天页即可对话；`+` 可发图片或文件

## 目录

```
OpenClawMobile/
├── project.yml                     # XcodeGen 工程定义（唯一事实来源）
├── OpenClawMobile.xcodeproj        # 生成产物
├── Package.swift                   # 仅用于 Mac 上对 Core 层做类型检查
├── Sources/
│   ├── App/                        # 组合根、启动、后台任务
│   ├── Auth/                       # Passkey（AuthenticationServices）
│   ├── Core/                       # 模型 / 网络 / 安全 / Tailscale（跨平台，可 swift build 校验）
│   ├── Design/                     # 设计令牌与通用组件
│   └── Features/                   # 会话、聊天、文件、设置、登录
├── Tests/                          # 单元测试（SSE、请求构造、重试、配置）
├── server/bridge/                  # Node 伴生服务
├── Scripts/                        # libtailscale 构建、冒烟测试
└── docs/                           # 架构设计、测试验证标准
```

## 当前验证状态

| 项目 | 状态 |
| --- | --- |
| 网关 `/health`、`/v1/models`、`/v1/chat/completions` SSE | 已在本机网关实测通过（经 `100.69.121.57`） |
| Bridge `/health`、鉴权拦截、文件上传、令牌下发 | 已实测通过 |
| Core 层编译 | `swift build --target OpenClawCore` 通过（含 `-D OPENCLAW_EMBEDDED_TAILSCALE` 分支） |
| Xcode 工程生成 | `xcodegen generate` 通过，Info.plist / entitlements 校验通过 |
| App 真机编译运行 | 需要 Xcode + 签名，本机未安装 Xcode，未执行 |
| Passkey 真机全链路 | 需要 HTTPS 域名 + AASA + 真机，未执行 |

## 说明与限制

- 内嵌 Tailscale：链接 `libtailscale_ios.a` 并打开 `OPENCLAW_EMBEDDED_TAILSCALE` 后，App 进程内跑 tsnet 节点，所有 URLSession 请求经 loopback SOCKS5 走出 tailnet；首次启动会自动弹出 Tailscale 网页登录，登录态持久化在本机，不需要 authkey。未链接时自动回退系统 Tailscale App 隧道。
- 真机包与 TestFlight：`.github/workflows/embedded.yml`（内嵌版未签名 IPA）、`.github/workflows/testflight.yml`（签名 + 上传，需 7 个 Secrets）。
- iOS 不允许第三方应用在后台长期维持隧道；后台仅做系统调度的低频体检（BGAppRefreshTask）。
- 修改网关地址到新的 IP 后，需要在 `project.yml` 的 `NSExceptionDomains` 中补充该 IP（iOS 17+ 的 ATS 规则）。
- 网关 Token 等价于 operator 权限，请勿写入日志或分享截图。

详细设计见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，验收标准见 [docs/TEST-PLAN.md](docs/TEST-PLAN.md)。