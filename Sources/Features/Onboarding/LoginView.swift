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
                        } else {
                            if passkeyReady {
                                PrimaryActionButton(title: "使用 Passkey 继续", icon: "person.badge.key.fill") {
                                    Task { await env.auth.signInWithPasskey(settings: env.settings) }
                                }
                            } else {
                                PrimaryActionButton(title: "使用 \(LocalUnlockService().biometryDescription) 解锁", icon: "faceid") {
                                    Task { await env.auth.unlockWithDevice(settings: env.settings) }
                                }
                            }

                            Button {
                                showTokenSheet = true
                            } label: {
                                Text("使用网关令牌登录")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                            }
                            .buttonStyle(.plain)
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

                    if !passkeyReady {
                        Text("提示：在「设置 → 认证」填入 Passkey 域名（RP ID）与 Bridge 地址后，即可使用无密码登录。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Spacing.lg)
                    }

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
                } header: {
                    Text("手动令牌")
                } footer: {
                    Text("令牌等价于网关 operator 权限，仅保存在本机钥匙串。可在 Mac 上执行 openclaw gateway token 查看。")
                }

                Section {
                    Button("验证并登录") {
                        showTokenSheet = false
                        Task { await env.auth.signInWithToken(tokenInput, settings: env.settings) }
                    }
                    .disabled(tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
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