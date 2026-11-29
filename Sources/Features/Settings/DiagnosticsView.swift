import SwiftUI
import UIKit

/// 诊断页：把「连不上」的排查路径收敛到一屏
struct DiagnosticsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var isTesting = false
    @State private var copied = false

    var body: some View {
        Form {
            Section("当前状态") {
                LabeledContent("Tailnet 驱动", value: env.tailnetKind.title)
                LabeledContent("连接状态", value: env.connection.status.label)
                LabeledContent("详情", value: env.connection.displayDetail)

                if let probe = env.connection.lastProbe {
                    LabeledContent("探测结果", value: probe.reachable ? "可达" : "不可达")
                    LabeledContent("往返时延", value: "\(probe.latencyMilliseconds) ms")
                    if let detail = probe.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task {
                        isTesting = true
                        await env.testConnection()
                        isTesting = false
                    }
                } label: {
                    HStack {
                        Label("立即探测", systemImage: "scope")
                        if isTesting { Spacer(); ProgressView() }
                    }
                }

                if let message = env.connectionTestMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("配置摘要") {
                Text(SettingsStore.diagnosticSummary(
                    settings: env.settings,
                    tailnet: env.connection.status,
                    probe: env.connection.lastProbe
                ))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            }

            Section("服务日志") {
                if DiagnosticLog.shared.entries.isEmpty {
                    Text("暂无日志").foregroundStyle(.secondary)
                } else {
                    ForEach(DiagnosticLog.shared.entries.reversed()) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.level.rawValue)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(color(for: entry.level))
                                .frame(width: 30, alignment: .leading)
                            Text(entry.message)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            Section {
                Button {
                    UIPasteboard.general.string = DiagnosticLog.shared.plainText
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制日志", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                Button(role: .destructive) {
                    DiagnosticLog.shared.clear()
                } label: {
                    Label("清空日志", systemImage: "trash")
                }
            }
        }
        .navigationTitle("诊断")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func color(for level: DiagnosticLog.Entry.Level) -> Color {
        switch level {
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        }
    }
}