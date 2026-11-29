# OpenClaw Mobile 应用架构设计

版本 1.0 · 目标平台 iOS 17+ · 交付形态：原生 SwiftUI App + Mac 伴生 Bridge

---

## 1. 目标与硬约束

### 1.1 目标

1. 启动即自动连入 Tailscale 网络，经内网访问 `100.69.121.57` 上的 OpenClaw 网关（默认 `18789`）。
2. 与网关的 agent 实时流式对话，支持图片/文件上传，支持基础参数（agent、温度、最大 Token、系统提示词、流式开关）配置。
3. 原生 iOS 观感（参考 ChatGPT 的信息层级），完整适配全系 iPhone。
4. 身份认证支持 Passkey 无密码登录，令牌只落在钥匙串。

### 1.2 iOS 平台的硬约束（决定了架构选型）

| 约束 | 影响 | 设计对策 |
| --- | --- | --- |
| 第三方 App 不能常驻后台维持 VPN 隧道 | 「后台保活」无法等同 Android 的前台服务 | 系统隧道模式下由 Tailscale 自己的 VPN 描述文件保活；App 侧用 `BGAppRefreshTask` 做低频体检 + 回前台立即重连 |
| 自建 VPN 需 Network Extension 权限，走特批 | 上架与分发成本高 | 提供两条通道：复用系统 Tailscale（默认）/ 内嵌 libtailscale（userspace，无需 NE 权限） |
| iOS 17+ ATS 默认禁止访问 IP 地址 | 直连 `100.x` 会抛 -1022 | `Info.plist` 在 `NSExceptionDomains` 中按 IP 与 CIDR 放行（`100.64.0.0/10` 覆盖全部 Tailscale IPv4） |
| Passkey 绑定 Relying Party 域名，必须有 HTTPS + AASA | 裸 IP 无法做 WebAuthn | Passkey 域名走 Tailscale Serve 签发的 `*.ts.net` 证书；未配置域名时降级为 Face ID/设备密码解锁 |
| `openclaw` 网关多 agent 时必须显式指定 agent | `/v1/chat/completions` 用 `openclaw/default` 会 400 | 客户端固定发送 `openclaw/<agentId>`，设置页可切换/自动拉取 |
| 后台网络请求受调度，可能被系统延迟 | 不能依赖后台完成长任务 | 聊天与上传都在前台完成；后台只做探活与会话续期 |

---

## 2. 总体架构

```
┌──────────────────────────── iPhone ────────────────────────────┐
│  SwiftUI (App)                                                  │
│  ├─ RootView ─ LoginView / ChatView                             │
│  ├─ AppEnvironment（组合根，@Observable）                        │
│  ├─ AuthController ── PasskeyService (AuthenticationServices)   │
│  │                     └─ LocalUnlockService (Face ID)          │
│  ├─ ConnectionController ── NetworkMonitor / ReachabilityProbe   │
│  ├─ ChatStore ── OpenClawClient (URLSession + SSE)              │
│  ├─ AttachmentService ── BridgeClient (multipart 上传)           │
│  └─ SessionStore / SettingsStore / KeychainStore / DiagnosticLog │
│                                                                 │
│  TailnetConnection（协议）                                        │
│  ├─ SystemTunnelConnection   → 依赖系统 Tailscale App 的隧道      │
│  └─ EmbeddedTailnetConnection→ libtailscale(C) + loopback SOCKS5 │
└───────────────┬───────────────────────────────┬────────────────┘
                │ WireGuard（Tailscale 加密）    │
        ┌───────▼────────┐              ┌───────▼───────────┐
        │ 100.69.121.57  │              │ 100.69.121.57     │
        │ :18789 Gateway │              │ :18790 Bridge     │
        │ /v1/chat/...   │              │ WebAuthn / 令牌 / 文件│
        └───────┬────────┘              └───────┬───────────┘
                │                               │
                └───────── Mac（OpenClaw）───────┘
                          工作区 / agents / 模型
```

要点：

- **App 不直连公网任何服务**，链路只在 iPhone ↔ Mac 之间（Tailscale 自带 WireGuard 加密）。
- **令牌最小化**：App 不保存用户密码；Passkey 登录后由 Bridge 下发网关 Bearer Token，App 只把它存进 Keychain。
- **可替换性**：Tailscale 驱动、认证方式、上传通道都是协议/工厂，便于替换或关闭。

---

## 3. 模块分层

| 层 | 目录 | 职责 | 依赖 |
| --- | --- | --- | --- |
| 表现层 | `Sources/Features`、`Sources/Design` | 聊天、输入条、设置、登录、诊断；设计令牌与组件 | SwiftUI |
| 状态层 | `Sources/App`、`Sources/Features/*Controller` | 组合根、生命周期、连接状态机、认证编排、聊天状态机 | Core |
| 领域/基础层 | `Sources/Core` | 模型、SSE 解析、HTTP 客户端、重试、Tailscale 驱动、Keychain、日志 | Foundation / Security / Network |
| 认证适配 | `Sources/Auth` | Passkey 注册与断言（`ASAuthorization`） | AuthenticationServices |
| 伴生服务 | `server/bridge` | WebAuthn 校验、网关令牌下发、文件落盘 | Node.js |

`Sources/Core` 不依赖 UIKit/SwiftUI，因此可以在没有 iOS SDK 的机器上用 `swift build` 做类型检查（`Package.swift` 即为此用途）。

---

## 4. 关键流程

### 4.1 启动与自动连接

```
App 启动
  └─ AppEnvironment.bootstrap()
       ├─ AuthController.bootstrap()  → 有会话且开启鉴权 ⇒ .locked；否则 .authenticated / .locked
       ├─ ChatStore.configure(...)    → 注入网关令牌（若有）
       ├─ BackgroundRefresh.register  → 登记 BGAppRefreshTask
       └─ 已认证且 autoConnect ⇒ ConnectionController.connect()
              ├─ connection.activate()（system: 空操作；embedded: tailscale_up + 本地代理）
              ├─ ReachabilityProbe ×3（退避 0.6s/1.2s）
              └─ 失败 ⇒ 指数退避自动重试（上限 6 次），并监听 NWPathMonitor
```

状态机：`inactive → activating → active / failed(reason)`，网络路径变化（Wi-Fi ↔ 蜂窝、隧道重建）会重新探测或重连。

### 4.2 流式聊天

```
ChatStore.send(text)
  ├─ 1. 附件上传（见 4.3）
  ├─ 2. 追加 user 消息 → 追加 assistant 占位（state=.streaming）
  ├─ 3. OpenClawClient.streamChat(...)
  │      POST /v1/chat/completions  {model:"openclaw/<agent>", user:"conv:<threadID>", stream:true}
  │      → URLSession.bytes → SSEParser（逐行）→ ChatStreamEvent
  │      .started(serverID) / .textDelta / .reasoningDelta / .finished / .failed
  └─ 4. 每个 .textDelta 就地拼接并写回消息 → SwiftUI 增量渲染
终止：用户点停止 → Task.cancel() → 关闭 socket；已生成内容保留并落盘
```

- **会话连续性**：`user: "conv:<UUID>"` 让网关把多轮请求归到同一个 agent session；切换「新对话」即换 UUID。
- **重试边界**：只在「建立请求/首字节前」按 `RetryPolicy` 重试，避免流中断后重复触发一次完整推理。
- **错误映射**：401/403 → 重新登录；429 → 展示 `Retry-After`；5xx → 可重试；解析失败 → 降级提示。

### 4.3 文件上传

```
用户选择（PhotosPicker / fileImporter）
  ├─ AttachmentService.stage()  → 复制进沙盒 Application Support/Attachments（≤25MB，最多 5 个）
  ├─ 发送时 AttachmentService.upload()
  │     POST {bridge}/files  multipart/form-data: file + fileName
  │     → 落到 Mac 的 ~/.openclaw/workspace/mobile-uploads/<ts>-<uuid>-<name>
  │     → 返回 {id, name, path, size, mimeType}
  └─ 消息里附上「【附件】文件名 已上传至：<path>」
```

- 图片（≤10MB）额外以 `data:image/...;base64` 直接放进消息的 `image_url` 分片，视觉模型可直接查看。
- 非图片统一走 Bridge 落盘，再由 agent 用 `read` / 工具处理，避免把大文件塞进上下文。
- 没有 Bridge 会话（手动令牌模式）时：图片仍可直传，其它文件会明确提示「上传失败」。

### 4.4 Passkey 登录与令牌获取

```
首次注册
  App → Bridge /auth/register/options {deviceName}
      ← {challengeId, rpId, challenge, userId, ...}
  App → ASAuthorizationPlatformPublicKeyCredentialProvider.createCredentialRegistrationRequest
      → 系统弹 Passkey/Face ID → attestation（Secure Enclave 私钥不外泄）
  App → Bridge /auth/register/verify {challengeId, credential}
      ← {deviceId, sessionToken, refreshToken, expiresIn}
  App → Bridge /gateway/token (Bearer sessionToken) ← {token}
  App → Keychain 保存 AuthSession（biometryCurrentSet 保护）

后续登录 / 会话过期
  /auth/login/options → 断言 → /auth/login/verify → /gateway/token
  sessionToken 临近过期（<5min）时用 refreshToken 静默续期
```

### 4.5 后台

`BGAppRefreshTask(com.openclaw.mobile.refresh)`：进入后台时预约，系统调度时执行
`refreshSessionIfNeeded → ChatStore.configure → connection.refreshProbe`，然后再次预约。
受 iOS 调度限制，不承诺固定频率；回前台时 `handleScenePhase(.active)` 会立即补一次探测。

---

## 5. 接口契约

### 5.1 OpenClaw 网关（已实测）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/health` | `{"ok":true,"status":"live"}`，用于探活（无需鉴权） |
| GET | `/v1/models` | 列出 agent 目标（`openclaw/<id>`），需 `Authorization: Bearer <token>` |
| POST | `/v1/chat/completions` | OpenAI 兼容；`stream:true` 时返回 SSE |

请求要点：

```json
{
  "model": "openclaw/coordinator",
  "user": "conv:<uuid>",
  "stream": true,
  "messages": [
    {"role": "system", "content": "..."},
    {"role": "user", "content": "文本"},
    {"role": "user", "content": [
      {"type": "text", "text": "看下这张图"},
      {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,..."}}
    ]}
  ],
  "max_tokens": 2048,
  "temperature": 0.7,
  "stream_options": {"include_usage": true}
}
```

响应（SSE）：`data: {"id":...,"choices":[{"delta":{"content":"..."},"finish_reason":null}]}` … `data: [DONE]`。

> 网关需开启 `gateway.http.endpoints.chatCompletions.enabled = true`（本项目已在 `~/.openclaw/openclaw.json` 中启用）。

### 5.2 Bridge（自建，`server/bridge`）

| 方法 | 路径 | 鉴权 | 说明 |
| --- | --- | --- | --- |
| GET | `/health` | 无 | 自身状态 + 网关可达性 |
| GET | `/.well-known/apple-app-site-association` | 无 | Passkey 域名关联文件（需 HTTPS 暴露） |
| POST | `/auth/register/options` | 无 | 生成注册挑战 |
| POST | `/auth/register/verify` | 无 | 校验 attestation，写入设备记录，签发会话 |
| POST | `/auth/login/options` | 无 | 生成断言挑战（`allowCredentials`） |
| POST | `/auth/login/verify` | 无 | 校验 assertion，更新 counter，签发会话 |
| POST | `/auth/refresh` | 无 | refreshToken → 新会话 |
| GET | `/gateway/token` | Bearer session | 下发网关令牌（`no-store`） |
| POST | `/files` | Bearer session | multipart 上传，≤25MB |

会话令牌为 HMAC-SHA256 签名的紧凑 Token（`body.sig`），有效期 1h；refresh 30d。
设备记录（credentialID / 公钥 / counter）落在 `server/bridge/data/devices.json`（0600）。

---

## 6. 安全设计

### 6.1 认证与凭据

| 资产 | 存放 | 保护 |
| --- | --- | --- |
| Passkey 私钥 | Secure Enclave | 系统托管，App 无法导出 |
| 网关 Bearer Token | Keychain | `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` + `.biometryCurrentSet`（更换面容/指纹即失效） |
| Bridge 会话 / refreshToken | Keychain（同 `AuthSession` 编码） | 同上 |
| 聊天记录 | 沙盒 Application Support | iOS 数据保护（默认 Complete Until First User Auth） |
| 诊断日志 | 内存环形缓冲（200 条） | 不记录令牌与正文 |

### 6.2 传输

- iPhone ↔ Mac 全程在 Tailscale 隧道内（WireGuard，端到端加密），网关与 Bridge 均只监听内网。
- 若配置了 `*.ts.net` 域名并启用 TLS，可将 `useTLS` 打开走 HTTPS（推荐）。
- URLSession 关闭系统代理（`connectionProxyDictionary = [:]`），避免内网流量被企业代理劫持。

### 6.3 威胁模型与缓解

| 威胁 | 缓解 |
| --- | --- |
| 手机丢失后被他人打开 App | 启动鉴权（Face ID / Passkey）+ Keychain 生物识别绑定；锁屏后会话不可读 |
| 令牌被日志/截图泄露 | 日志只记录事件；令牌永不打印；诊断页只展示配置摘要 |
| 局域网/公网扫描网关 | 网关 `bind: lan` + Bearer 鉴权；Bridge 只允许 tailnet 访问；AASA 与 WebAuthn 校验来源 |
| 重放断言 | 挑战一次性、5 分钟过期；登录成功后 counter 更新 |
| 伪造 Bridge 响应 | 真机 Passkey 流程中 RP ID 与 origin 强校验；令牌只在 TLS/隧道内传递 |
| 附加依赖风险 | 后端仅 `express`/`multer`/`@simplewebauthn/server`，版本锁定；App 零第三方依赖 |

### 6.4 最小权限建议

- 网关 Token 具备 operator 权限，建议只在 tailnet 内使用；如担心，可在网关上为本 App 单独配置 `gateway.http.endpoints.chatCompletions` 的访问策略。
- Bridge 的 `/gateway/token` 只返回令牌，不做代理，便于审计与吊销（删除设备记录即可）。

---

## 7. Tailscale 集成

### 7.1 两条通道

| | 系统 Tailscale App（默认回退） | 内嵌 libtailscale |
| --- | --- | --- |
| 原理 | 系统已建立 NE 隧道，100.x 由系统路由 | `tsnet` userspace 节点，App 自己就是 tailnet 成员 |
| 前置 | iPhone 安装 Tailscale 并登录同一 tailnet | 链接 `libtailscale_ios.a` + `-D OPENCLAW_EMBEDDED_TAILSCALE`，首次用网页登录 |
| 覆盖范围 | 整个系统的流量 | **应用内全部 URLSession 流量**都走 tailnet |
| 后台 | Tailscale 自己的 VPN 配置保活 | App 被挂起后连接停摆，回前台重建节点 |
| 上架 | 无额外权限 | 无 Network Extension 权限，但需说明 VPN 用途 |

运行时自动选择：`EmbeddedTailnetConnection.isLinked` 为真则内嵌，否则回退系统隧道；设置页可手动切换（不可用时禁用并给出原因）。

### 7.2 内嵌实现细节

`libtailscale` 提供 C API（`tailscale.h`），Swift 通过 `@_silgen_name` 直接绑定符号，避免 bridging header：

| 阶段 | 调用 | 说明 |
| --- | --- | --- |
| 启动 | `tailscale_new` → `set_dir` / `set_hostname` / `set_logfd` → `tailscale_start` | `start` 非阻塞，立即返回 |
| 登录 | `tailscale_status_json` 轮询 `AuthURL` | 走 tsnet 内存 LocalAPI，进程挂起后仍可读 |
| 就绪 | `BackendState == "Running"` → `tailscale_loopback` | 拿到 `127.0.0.1:<port>` 与 32 字节 SOCKS5 凭据 |
| 全流量 | `URLSessionConfiguration.proxyConfigurations` | SOCKS5 用户名固定 `tsnet`，密码为 loopback 凭据 |

```
tailscale_start ──轮询 status_json──► NeedsLogin ─► AuthURL ─► SFSafariViewController 网页登录
                                   └► Running ─► tailscale_loopback ─► URLSession(SOCKS5) ─► 100.69.121.57:18789
```

要点：

- 登录是**交互式网页**流程，不需要 authkey；登录状态落在 `Application Support/tailnet-state`，之后冷启动自动恢复。
- `tailscale_status_json` 特意不用 loopback HTTP `/status`：iOS 挂起后 loopback 监听可能被系统回收，而内存 LocalAPI 不会。
- 一旦出现「前台恢复后探测失败」，控制器会 `restart()` 整个节点（身份已持久化，约 1 秒恢复），并重建 URLSession 与探针。
- 状态目录必须持久化，否则每次冷启动都会重新登录。

### 7.3 稳定性策略

1. 启动后 3 次退避探测，失败进入指数退避重连（0.4s→12s，上限 6 次）；「需网页登录」不进入自动重试，等用户完成授权。
2. 登录完成后由节点监视任务回调 `onReady`，自动重探网关，无需用户手动刷新。
3. `NWPathMonitor` 监听路径变化，网络恢复或切换时自动重连。
4. 回前台立即探测；探测失败则重建内嵌节点（应对 loopback 被系统回收）。
5. 后台任务只做体检与会话续期，不发起长请求。
6. 每次请求带超时（连接 120s、资源 600s），SSE 断流由上层状态机收尾。

### 7.4 分发

| 产物 | 工作流 | 说明 |
| --- | --- | --- |
| 未签名 IPA（系统隧道） | `.github/workflows/ios.yml` → `device-ipa` | 自签重签名安装 |
| 未签名 IPA（内嵌 Tailscale） | `.github/workflows/embedded.yml` | 自动 `make c-archive-ios` 后编译并链接 |
| TestFlight | `.github/workflows/testflight.yml` | 需要 7 个 Secrets（见文件头注释），archive → export → `altool --upload-app` |

内嵌构建的三项关键编译设置（工作流已内置）：

```
SWIFT_ACTIVE_COMPILATION_CONDITIONS = OPENCLAW_EMBEDDED_TAILSCALE
LIBRARY_SEARCH_PATHS = <repo>/vendor/libtailscale
OTHER_LDFLAGS = -ltailscale_ios -lresolv -Wl,-no_compact_unwind
```

---

## 8. 全系 iPhone 适配

| 维度 | 做法 |
| --- | --- |
| 尺寸 | 全面布局约束，内容最大宽度 720pt；竖屏撑满、横屏/大屏居中，避免超长行 |
| 安全区 | `safeAreaInset` 承载输入条，刘海/灵动岛/Home Indicator 自适应 |
| 键盘 | 输入条随键盘上推；`scrollDismissesKeyboard(.interactively)` 支持手势收起 |
| Dynamic Type | 全部使用语义字号（`.body`、`.headline`、`.footnote`），气泡自适应换行 |
| 深色模式 | 使用系统语义色（`systemGroupedBackground`、`secondarySystemGroupedBackground`），品牌渐变双色适配 |
| 触控 | 主要按钮 ≥44pt 命中区；`+`/发送为 34pt 圆形按钮，间距 10pt |
| 横屏 | 不做固定高度假设；消息流与输入条按可用高度压缩 |
| 无障碍 | 状态胶囊、发送/停止、附件移除均有 `accessibilityLabel`；颜色不作为唯一信息载体（同时展示文案） |
| 性能 | 消息列表 `LazyVStack`；流式增量只更新当前气泡；日志与请求体均有上限 |

---

## 9. 可观测性与错误处理

- 统一错误模型 `AppError`：配置 / 未认证 / 隧道不可达 / 传输 / 鉴权 / 限流 / 服务端 / 解析 / 取消，且标注是否可重试。
- 诊断页展示：驱动、状态、探测时延、配置摘要、环形日志，可一键复制。
- 探针把 `NSURLError` 翻译成可操作提示（超时→检查 Tailscale 与 Mac 在线；端口不通→检查监听与防火墙）。
- `Scripts/smoke-test.sh` 可在 Mac 侧验证网关与 Bridge 契约，快速区分「服务问题」与「App 问题」。

---

## 10. 部署（Mac 侧）

### 10.1 网关

```json5
{
  gateway: {
    port: 18789,
    bind: "lan",
    auth: { mode: "token", token: "<your-token>" },
    http: { endpoints: { chatCompletions: { enabled: true } } }
  }
}
```

### 10.2 Bridge 常驻（launchd）

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.openclaw.bridge</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/bin/node</string>
    <string>/Users/&lt;you&gt;/OpenClawMobile/server/bridge/server.mjs</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>BRIDGE_PORT</key><string>18790</string>
    <key>RPX_ID</key><string>mac.your-tailnet.ts.net</string>
    <key>RPX_ORIGIN</key><string>https://mac.your-tailnet.ts.net</string>
    <key>APPLE_TEAM_ID</key><string>YOURTEAMID</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/openclaw-bridge.log</string>
  <key>StandardErrorPath</key><string>/tmp/openclaw-bridge.err</string>
</dict>
</plist>
```

### 10.3 Passkey 域名（可选但推荐）

```bash
tailscale serve --bg --https=443 http://127.0.0.1:18790
# 得到 https://<machine>.<tailnet>.ts.net
# 把该域名填入 App 的「Passkey 域名」，并在 Backend 设置 RPX_ID / RPX_ORIGIN
# 在 Xcode 的 Associated Domains 里填 webcredentials:<该域名>（project.yml 中已留占位）
```

---

## 11. 已知限制与后续路线

1. **真机 Passkey** 需要 Apple Developer 账号、`webcredentials` 关联域与 HTTPS 域名，当前代码已实现完整流程，待真机验收。
2. **内嵌 Tailscale** 需 Go 工具链构建 `libtailscale_ios.a`（CI 已自动化）；未构建时自动走系统隧道。iOS 挂起后 loopback 可能被回收，回前台会重建节点。
3. **单会话模型**：当前保留一条会话并持久化；多会话/分支（fork）可基于 `ChatPersistence` 扩展为列表。
4. **无语音**：网关支持 Talk/WebRTC，可作为下一阶段能力。
5. **App 图标** 为占位（`Assets.xcassets/AppIcon` 空槽），发布前需补齐 1024px 图。