import SwiftUI
import UIKit

/// 登录/解锁页：Passkey 主路径 + 设备生物识别兜底 + 手动令牌应急
struct LoginView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var showTokenSheet = false
    @State private var tokenInput = ""

    private var passkeyReady: Bool {
        !env.settings.passkeyRelyingPartyID.isEmpty && env.settings.bridgeURL != nil
    }

    private var isWorking: Bool {
        if case .working = env.auth.phase { return true }
        return false
    }

    private var workingTitle: String {
        if case .working(let title) = env.auth.phase { return title }
        return ""
    }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: Theme.Spacing.lg) {
                    Spacer(minLength: 40)

                    AppMark(size: 72)
                        .shadow(color: Theme.userBubbleBottom.opacity(0.35), radius: 18, y: 8)

                    VStack(spacing: 8) {
                        Text("OpenClaw")
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                        Text("通过 Tailscale 内网，安全地连接你 Mac 上的 OpenClaw")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Spacing.lg)
                    }

                    VStack(spacing: Theme.Spacing.sm) {
                        if isWorking {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(workingTitle)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, Theme.Spacing.sm)
                        } else if env.auth.hasConfiguredSignIn {
                            // 已经登录过一次：只需解锁，点一下就会弹 Face ID（启动时也会自动弹）
                            PrimaryActionButton(title: "使用 \(LocalUnlockService().biometryDescription) 解锁", icon: "faceid") {
                                Task { await env.auth.unlockWithDevice(settings: env.settings) }
                            }

                            if passkeyReady {
                                Button {
                                    Task { await env.auth.signInWithPasskey(settings: env.settings) }
                                } label: {
                                    secondaryLabel("改用 Passkey 重新登录")
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                showTokenSheet = true
                            } label: {
                                secondaryLabel("使用网关令牌登录")
                            }
                            .buttonStyle(.plain)
                        } else if passkeyReady {
                            PrimaryActionButton(title: "使用 Passkey 完成首次设置", icon: "person.badge.key.fill") {
                                Task { await env.auth.signInWithPasskey(settings: env.settings) }
                            }

                            Button {
                                showTokenSheet = true
                            } label: {
                                secondaryLabel("使用网关令牌登录")
                            }
                            .buttonStyle(.plain)
                        } else {
                            PrimaryActionButton(title: "输入网关令牌完成首次设置", icon: "key.fill") {
                                showTokenSheet = true
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.top, Theme.Spacing.sm)

                    if let message = env.auth.lastErrorMessage {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Theme.Spacing.lg)
                    }

                    Text(env.auth.hasConfiguredSignIn
                         ? "已保存登录状态：每次打开只需通过 \(LocalUnlockService().biometryDescription)，验证通过即进入主界面。"
                         : "首次使用需要设置一次：用 Passkey 或网关令牌完成登录。设置完成后，之后打开应用会自动要求 \(LocalUnlockService().biometryDescription)，无需再手动登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.Spacing.lg)

                    Spacer(minLength: 20)

                    Text("Passkey 私钥保存在 Secure Enclave；网关令牌加密存放于本机钥匙串，不会上传。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.Spacing.xl)
                        .padding(.bottom, Theme.Spacing.lg)
                }
                .frame(maxWidth: Theme.contentMaxWidth(for: UIScreen.main.bounds.width))
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showTokenSheet) {
            tokenSheet
                .presentationDetents([.height(300)])
        }
        .task {
            // 兜底：即使 bootstrap 没来得及触发，锁屏出现时也自动认证一次
            await env.auth.autoUnlockIfNeeded(settings: env.settings)
        }
    }

    private func secondaryLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private var background: some View {
        LinearGradient(
            colors: [
                Theme.userBubbleTop.opacity(0.22),
                Theme.pageBackground,
                Theme.pageBackground,
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var tokenSheet: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("网关 Bearer Token", text: $tokenInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    Button {
                        if let text = UIPasteboard.general.string {
                            tokenInput = text
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }

                    if !tokenInput.isEmpty {
                        Text("已输入 \(OpenClawClient.normalizedToken(tokenInput).count) 个字符（自动去掉引号、Bearer 前缀与换行）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("手动令牌")
                } footer: {
                    Text("在 Mac 上打开 ~/.openclaw/openclaw.json，复制 gateway.auth.token 的值。令牌等价于网关 operator 权限，仅保存在本机钥匙串。")
                }

                Section {
                    if let message = env.auth.lastErrorMessage, showTokenSheet {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    Button("验证并登录") {
                        Task {
                            await env.auth.signInWithToken(tokenInput, settings: env.settings)
                            if env.auth.phase == .authenticated {
                                showTokenSheet = false
                            }
                        }
                    }
                    .disabled(OpenClawClient.normalizedToken(tokenInput).isEmpty || isWorking)
                }
            }
            .navigationTitle("令牌登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { showTokenSheet = false }
                }
            }
        }
    }
}

struct PrimaryActionButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(
                LinearGradient(
                    colors: [Theme.userBubbleTop, Theme.userBubbleBottom],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
            )
            .shadow(color: Theme.userBubbleBottom.opacity(0.3), radius: 10, y: 6)
        }
        .buttonStyle(.plain)
    }
}