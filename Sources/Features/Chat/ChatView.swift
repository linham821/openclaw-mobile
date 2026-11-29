import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// 主聊天界面：参考 ChatGPT 的信息层级 —— 顶部状态、中部消息流、底部悬浮输入条
struct ChatView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var draft = ""
    @State private var showSettings = false
    @State private var showClearConfirm = false
    @FocusState private var composerFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if env.chat.thread.messages.isEmpty {
                    emptyState
                } else {
                    messageList
                }
            }
            .background(Theme.pageBackground)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ComposerBar(draft: $draft, focused: $composerFocused)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .confirmationDialog("开始新对话？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("清空并新建", role: .destructive) {
                    env.chat.newConversation()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("当前对话记录会从本机移除，Mac 上的 agent 会话仍然保留。")
            }
            .alert("出错了", isPresented: errorBinding) {
                Button("知道了", role: .cancel) { env.chat.clearError() }
            } message: {
                Text(env.chat.errorMessage ?? "")
            }
        }
    }

    // MARK: - 消息流

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.md) {
                    ForEach(Array(env.chat.thread.messages.enumerated()), id: \.element.id) { index, message in
                        MessageRow(
                            message: message,
                            isLast: index == env.chat.thread.messages.count - 1,
                            isStreaming: env.chat.isStreaming
                        ) {
                            env.chat.regenerate()
                        }
                        .id(message.id)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.top, Theme.Spacing.sm)
                .padding(.bottom, Theme.Spacing.sm)
                .frame(maxWidth: Theme.contentMaxWidth(for: UIScreen.main.bounds.width))
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: env.chat.thread.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: env.chat.thread.messages.last?.text) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: composerFocused) { _, focused in
                if focused { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
        }
    }

    // MARK: - 空态

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.lg) {
                Spacer(minLength: 48)
                AppMark(size: 60)
                VStack(spacing: 6) {
                    Text("今天想处理什么？")
                        .font(.system(.title2, design: .rounded).weight(.semibold))
                    Text("消息经由 Tailscale 内网直达你的 Mac，不经过任何第三方服务器")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, Theme.Spacing.md)

                VStack(spacing: Theme.Spacing.xs) {
                    ForEach(suggestions, id: \.title) { item in
                        SuggestionChip(title: item.title, icon: item.icon) {
                            draft = item.prompt
                            composerFocused = true
                        }
                    }
                }
                .padding(.top, Theme.Spacing.sm)

                connectionSummary
                    .padding(.top, Theme.Spacing.md)
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .frame(maxWidth: Theme.contentMaxWidth(for: UIScreen.main.bounds.width))
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var connectionSummary: some View {
        VStack(spacing: 6) {
            StatusPill(status: env.connection.status, detail: env.connection.displayDetail)
            Text(env.connection.displayDetail)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .onTapGesture { showSettings = true }
    }

    private var suggestions: [(title: String, icon: String, prompt: String)] {
        [
            ("整理今天的待办", "checklist", "帮我梳理今天最重要的三件事，并给出可执行的时间安排。"),
            ("总结一份文档", "doc.text", "我会上传一份文档，请提炼要点并给出行动建议。"),
            ("查看 Mac 上的任务", "desktopcomputer", "列出当前 Mac 上正在进行的任务与进度。"),
            ("写一段产品文案", "text.bubble", "帮我写一段 100 字以内的产品介绍文案，语气克制专业。"),
        ]
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showSettings = true
            } label: {
                Image(systemName: env.connection.status.iconName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(env.connection.status.tint)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("连接状态：\(env.connection.status.label)，点按打开设置")
        }

        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text("OpenClaw")
                    .font(.headline)
                Text(env.settings.agentID.isEmpty ? "default" : env.settings.agentID)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    env.chat.newConversation()
                } label: {
                    Label("新对话", systemImage: "square.and.pencil")
                }
                Button {
                    env.reconnect()
                } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
                Divider()
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清空当前对话", systemImage: "trash")
                }
                Button {
                    showSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .medium))
            }
            .accessibilityLabel("更多操作")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { env.chat.errorMessage != nil },
            set: { if !$0 { env.chat.clearError() } }
        )
    }
}