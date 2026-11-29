import SwiftUI
import UIKit

/// 设置面板：连接 / 认证 / Tailscale / 模型参数 / 诊断
struct SettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var draft: AppSettings = AppSettings()
    @State private var showTokenReset = false

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                tailscaleSection
                authSection
                modelSection
                diagnosticsSection
                aboutSection
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        env.apply(settings: draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                draft = env.settings
            }
        }
    }

    // MARK: - 连接

    private var connectionSection: some View {
        Section {
            LabeledContent("网关地址") {
                TextField("100.69.121.57", text: $draft.host)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }

            LabeledContent("端口") {
                TextField("18789", value: $draft.port, format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
            }

            Toggle("使用 TLS（HTTPS）", isOn: $draft.useTLS)

            LabeledContent("Agent") {
                Picker("Agent", selection: $draft.agentID) {
                    ForEach(agentOptions, id: \.self) { id in
                        Text(id).tag(id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            LabeledContent("Bridge 地址") {
                TextField("http://100.69.121.57:18790", text: $draft.bridgeBaseURL)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }

            Button {
                Task { await env.testConnection() }
            } label: {
                Label("测试连接", systemImage: "waveform.path.ecg")
            }

            if let message = env.connectionTestMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(message.hasPrefix("网关可达") ? .green : .secondary)
            }
        } header: {
            Text("网关连接")
        } footer: {
            Text("默认指向 Mac 的 Tailscale 地址。多 agent 部署时必须显式选择 Agent，否则网关会拒绝请求。")
        }
    }

    private var agentOptions: [String] {
        let discovered = env.agentTargets.map { $0.replacingOccurrences(of: "openclaw/", with: "") }
        var options = discovered.filter { $0 != "openclaw" && $0 != "default" }
        if options.isEmpty { options = ["coordinator", "researcher", "writer", "reviewer"] }
        if !options.contains(draft.agentID) { options.insert(draft.agentID, at: 0) }
        return options
    }

    // MARK: - Tailscale

    private var tailscaleSection: some View {
        Section {
            Picker("连接方式", selection: Binding(
                get: { env.tailnetKind },
                set: { env.switchTailnetKind($0) }
            )) {
                ForEach(TailnetKind.allCases) { kind in
                    Text(kind.title)
                        .tag(kind)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            HStack(spacing: 8) {
                Circle()
                    .fill(env.connection.status.isActive ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(env.connection.displayDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Toggle("启动后自动连接", isOn: $draft.autoConnectOnLaunch)
            Toggle("后台保活体检", isOn: $draft.backgroundKeepAlive)

            if env.tailnetKind == .embedded {
                LabeledContent("节点状态") {
                    Text(env.connection.nodeDetail ?? env.connection.status.label)
                        .foregroundStyle(env.connection.status.isActive ? .green : .secondary)
                }

                Button {
                    env.presentTailnetLogin()
                } label: {
                    Label("登录 Tailscale 账号", systemImage: "person.badge.key")
                }

                if let url = env.connection.loginURL {
                    Button {
                        UIPasteboard.general.string = url.absoluteString
                    } label: {
                        Label("复制登录链接", systemImage: "doc.on.doc")
                    }
                }
            }

            Button {
                env.reconnect()
            } label: {
                Label("立即重新连接", systemImage: "bolt.horizontal.circle")
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text("内嵌模式：App 进程内运行 Tailscale 节点，应用内全部网络请求都经 tailnet 出口，无需安装其它 App。首次使用需在自动弹出的网页里登录 Tailscale 账号，登录状态保存在本机，之后自动恢复。")
        }
    }

    // MARK: - 认证

    private var authSection: some View {
        Section {
            Toggle("启动时需要解锁", isOn: $draft.requireAuthentication)

            LabeledContent("Passkey 域名（RP ID）") {
                TextField("mac.tailnet-xxxx.ts.net", text: $draft.passkeyRelyingPartyID)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            LabeledContent("当前登录方式") {
                Text(env.auth.session?.method.title ?? "未登录")
                    .foregroundStyle(.secondary)
            }

            if env.auth.session?.method == .passkey {
                LabeledContent("设备 ID") {
                    Text(String((env.auth.session?.deviceID ?? "").prefix(8)))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Button(role: .destructive) {
                env.signOut()
                dismiss()
            } label: {
                Label("退出登录并清除会话", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } header: {
            Text("身份认证")
        } footer: {
            Text("Passkey 需要 Bridge 在 HTTPS 域名上提供 AASA 与 WebAuthn 接口。未配置域名时使用 Face ID / 设备密码解锁。")
        }
    }

    // MARK: - 模型参数

    private var modelSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("温度")
                    Spacer()
                    Text(String(format: "%.2f", draft.temperature))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $draft.temperature, in: 0...2, step: 0.05)
            }

            Stepper(value: $draft.maxTokens, in: 128...32768, step: 256) {
                LabeledContent("最大输出 Token") {
                    Text("\(draft.maxTokens)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Toggle("流式输出", isOn: $draft.streamingEnabled)

            VStack(alignment: .leading, spacing: 6) {
                Text("系统提示词")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                TextEditor(text: $draft.systemPrompt)
                    .frame(minHeight: 88)
                    .font(.footnote)
            }
        } header: {
            Text("模型参数")
        } footer: {
            Text("参数透传给网关 agent；系统提示词会作为首条 system 消息附加到每次请求。")
        }
    }

    // MARK: - 诊断与关于

    private var diagnosticsSection: some View {
        Section {
            NavigationLink {
                DiagnosticsView()
            } label: {
                Label("连接诊断与服务日志", systemImage: "stethoscope")
            }

            Button {
                env.chat.newConversation()
            } label: {
                Label("新建对话", systemImage: "square.and.pencil")
            }
        } header: {
            Text("诊断")
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("版本", value: "1.0.0 (1)")
            LabeledContent("传输", value: "Tailscale 内网 + HTTP/SSE")
            LabeledContent("认证", value: "Passkey (WebAuthn) + Keychain")
        } header: {
            Text("关于")
        } footer: {
            Text("所有消息仅在你的 iPhone 与 Mac 之间传输；OpenClaw 网关令牌等价于 operator 权限，请勿分享。")
        }
    }
}