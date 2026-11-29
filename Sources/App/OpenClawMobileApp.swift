import SwiftUI

@main
struct OpenClawMobileApp: App {
    @State private var environment = AppEnvironment()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(environment)
                .tint(Theme.accent)
                .onChange(of: scenePhase) { _, newPhase in
                    Task { await environment.handleScenePhase(newPhase) }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        @Bindable var env = env
        Group {
            switch env.auth.phase {
            case .authenticated:
                ChatView()
            case .launching:
                LaunchView()
            case .locked, .working:
                LoginView()
            }
        }
        .animation(.easeInOut(duration: 0.22), value: env.auth.phase)
        .task { await env.bootstrap() }
        // 内嵌节点首次使用需要网页登录 Tailscale：启动拿到链接后自动弹出
        .sheet(item: $env.tailnetLoginRequest) { request in
            TailscaleLoginView(url: request.url) {
                env.finishTailnetLogin()
            }
            .ignoresSafeArea()
        }
    }
}

struct LaunchView: View {
    var body: some View {
        ZStack {
            Theme.pageBackground.ignoresSafeArea()
            VStack(spacing: Theme.Spacing.md) {
                AppMark(size: 64)
                Text("OpenClaw")
                    .font(.title2.weight(.semibold))
                ProgressView()
                    .padding(.top, Theme.Spacing.xs)
                Text("正在通过 Tailscale 内网连接你的 Mac")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(Theme.Spacing.xl)
        }
    }
}

/// 品牌标记：渐变圆角方块 + 爪印，纯 SwiftUI 绘制，无需图片资源
struct AppMark: View {
    var size: CGFloat = 44

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [Theme.userBubbleTop, Theme.userBubbleBottom],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Image(systemName: "pawprint.fill")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(Theme.userBubbleForeground.opacity(0.9))
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}