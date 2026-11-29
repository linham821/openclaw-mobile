import SwiftUI
import UIKit

/// 设计令牌：对齐 iOS 系统语义色与 HIG 间距，深浅色自动适配。
enum Theme {
    // 品牌色（Tailscale 绿系，跟随 Assets 中的 AccentColor）
    static let accent = Color.accentColor

    // 气泡
    static let userBubbleTop = Color(red: 0.36, green: 0.86, blue: 0.62)
    static let userBubbleBottom = Color(red: 0.10, green: 0.68, blue: 0.44)
    static let assistantBubble = Color(.secondarySystemGroupedBackground)
    static let userBubbleForeground = Color(red: 0.03, green: 0.16, blue: 0.11)

    // 表面
    static let pageBackground = Color(.systemGroupedBackground)
    static let elevatedSurface = Color(.secondarySystemGroupedBackground)

    // 圆角
    enum Radius {
        static let bubble: CGFloat = 20
        static let card: CGFloat = 16
        static let control: CGFloat = 12
        static let pill: CGFloat = 999
    }

    enum Spacing {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
        static let xl: CGFloat = 32
    }

    /// 内容最大宽度：iPhone 竖屏撑满，横屏/大屏时保持可读行长
    static func contentMaxWidth(for width: CGFloat) -> CGFloat {
        min(width - 32, 720)
    }
}

extension View {
    /// 统一卡片外观
    func cardStyle(padding: CGFloat = Theme.Spacing.md) -> some View {
        self
            .padding(padding)
            .background(Theme.elevatedSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}