import SwiftUI
import UIKit

/// 顶部连接状态胶囊：一眼看清 tailnet/网关是否可达
struct StatusPill: View {
    let status: TailnetStatus
    let detail: String

    private var color: Color { status.tint }

    private var icon: String { status.iconName }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(status.label)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
        .accessibilityLabel("连接状态：\(status.label)，\(detail)")
    }
}

/// 状态的外观定义：胶囊与导航栏图标共用，避免两处各写一份
extension TailnetStatus {
    var tint: Color {
        switch self {
        case .active: return .green
        case .activating: return .orange
        case .needsLogin: return .blue
        case .failed: return .red
        case .inactive: return .secondary
        }
    }

    var iconName: String {
        switch self {
        case .active: return "bolt.horizontal.circle.fill"
        case .activating: return "arrow.triangle.2.circlepath"
        case .needsLogin: return "person.badge.key.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .inactive: return "bolt.slash.fill"
        }
    }
}

/// 发送按钮 / 圆形图标按钮
struct CircleIconButton: View {
    let systemName: String
    var filled: Bool = true
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(filled ? Color.white : Color.primary)
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(filled ? (enabled ? Theme.accent : Color.secondary.opacity(0.4))
                                         : Color(.tertiarySystemFill))
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(systemName == "arrow.up" ? "发送" : "停止生成")
    }
}

/// 空态推荐问题
struct SuggestionChip: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.accent)
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
            .background(Theme.elevatedSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
}

/// 附件胶囊（文件名 + 大小 + 上传进度）
struct AttachmentChip: View {
    let attachment: ChatAttachment
    var onRemove: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: attachment.isImage ? "photo" : "doc.text")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.accent)

            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.fileName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除附件")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.tertiarySystemFill), in: Capsule())
    }

    private var subtitle: String {
        switch attachment.state {
        case .uploaded:
            if attachment.remotePath != nil {
                return "已上传 · \(attachment.sizeDescription)"
            }
            return "已上传"
        case .uploading:
            return "上传中 \(Int(attachment.progress * 100))%"
        case .failed:
            return "上传失败 · 点击移除"
        case .staged:
            return attachment.sizeDescription
        }
    }
}

/// 代码块/等宽内容的轻量容器
struct CodeBlock: View {
    let code: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(code)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
        }
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Markdown 渲染：模型输出常用 **加粗**、列表、`代码`，
/// 用 AttributedString 解析，失败时降级为纯文本，保证任何输出都可见。
struct MarkdownText: View {
    let text: String

    var body: some View {
        Text(attributed)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .full
        options.allowsExtendedAttributes = true
        if let parsed = try? AttributedString(markdown: text, options: options) {
            return parsed
        }
        return AttributedString(text)
    }
}