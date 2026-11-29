import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// 底部输入条：附件入口、自适应多行输入、发送/停止
struct ComposerBar: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var draft: String
    @FocusState.Binding var focused: Bool

    @State private var showAttachDialog = false
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var photoItems: [PhotosPickerItem] = []

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        env.chat.canSend && (!trimmedDraft.isEmpty || !env.chat.pendingAttachments.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !env.chat.pendingAttachments.isEmpty {
                attachmentStrip
            }

            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    showAttachDialog = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加附件")

                TextField("给 OpenClaw 发消息…", text: $draft, axis: .vertical)
                    .focused($focused)
                    .font(.body)
                    .lineLimit(1...6)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .submitLabel(.send)
                    .onSubmit(sendIfPossible)

                if env.chat.isStreaming {
                    CircleIconButton(systemName: "stop.fill", filled: true) {
                        env.chat.stop()
                    }
                } else {
                    CircleIconButton(systemName: "arrow.up", filled: true, enabled: canSend, action: sendIfPossible)
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.top, Theme.Spacing.xs)
            .padding(.bottom, Theme.Spacing.xs)

            Text(hint)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 6)
        }
        .background(.bar)
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
        .confirmationDialog("添加内容", isPresented: $showAttachDialog, titleVisibility: .hidden) {
            Button("从相册选择照片") {
                showPhotoPicker = true
            }
            Button("选择文件") {
                showFileImporter = true
            }
            Button("取消", role: .cancel) {}
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoItems,
            maxSelectionCount: AttachmentService.maxAttachmentCount,
            matching: .images
        )
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                for (index, item) in items.enumerated() {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        env.chat.addImage(data: data, suggestedName: "照片-\(index + 1).jpeg")
                    }
                }
                photoItems = []
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                urls.forEach { env.chat.addAttachment(from: $0) }
            case .failure(let error):
                DiagnosticLog.shared.warning("文件选择失败：\(error.localizedDescription)")
            }
        }
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(env.chat.pendingAttachments) { attachment in
                    AttachmentChip(attachment: attachment) {
                        env.chat.removePendingAttachment(attachment.id)
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.xs)
        }
    }

    private var hint: String {
        if env.connection.status.isActive {
            return "Tailscale 内网直连 · 消息不经过第三方服务器"
        }
        switch env.connection.status {
        case .failed:
            return "网关不可达，可在设置中重新连接"
        case .activating:
            return "正在建立 Tailscale 连接…"
        default:
            return "尚未连接，点击左上角状态查看详情"
        }
    }

    private func sendIfPossible() {
        guard canSend else { return }
        env.chat.send(text: draft)
        draft = ""
    }
}