import SwiftUI
import UIKit

/// 单条消息渲染：用户气泡右对齐、助手消息全宽 + Markdown
struct MessageRow: View {
    let message: ChatMessage
    let isLast: Bool
    let isStreaming: Bool
    var onRegenerate: () -> Void

    @State private var copied = false

    var body: some View {
        Group {
            if message.role == .user {
                userRow
            } else {
                assistantRow
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    // MARK: - 用户

    private var userRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(message.attachments) { attachment in
                            AttachmentChip(attachment: attachment)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.body)
                        .foregroundStyle(Theme.userBubbleForeground)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            LinearGradient(
                                colors: [Theme.userBubbleTop, Theme.userBubbleBottom],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.bubble, style: .continuous)
                        )
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - 助手

    private var assistantRow: some View {
        HStack(alignment: .top, spacing: 10) {
            AppMark(size: 28)

            VStack(alignment: .leading, spacing: 8) {
                if message.text.isEmpty, message.state == .streaming {
                    TypingIndicator()
                        .padding(.vertical, 6)
                } else {
                    MarkdownText(text: message.text)
                        .font(.body)
                        .foregroundStyle(message.state == .failed ? Color.red : Color.primary)
                }

                if let serverID = message.serverID, message.state == .failed {
                    Text("请求 ID：\(serverID)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if isLast, !isStreaming {
                    footerActions
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private var footerActions: some View {
        HStack(spacing: 14) {
            Button {
                UIPasteboard.general.string = message.text
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    copied = false
                }
            } label: {
                Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Button(action: onRegenerate) {
                Label("重新生成", systemImage: "arrow.clockwise")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 2)
    }
}

/// 等待首个 token 时的三点动画
struct TypingIndicator: View {
    @State private var phase: Int = 0

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(Color.secondary.opacity(phase == index ? 0.85 : 0.3))
                    .frame(width: 7, height: 7)
                    .scaleEffect(phase == index ? 1.15 : 0.9)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: phase)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 350_000_000)
                phase = (phase + 1) % 3
            }
        }
        .accessibilityLabel("正在生成回答")
    }
}