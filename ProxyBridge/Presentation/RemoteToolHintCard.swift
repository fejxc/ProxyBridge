import SwiftUI

/// 远端依赖缺失提示卡（P2）：从「如实报障」到「给出下一步」。
/// 缺 curl 时提供安装指引复制 + 一键重试验证（App 不代装软件）。
@MainActor
struct RemoteToolHintCard: View {
    let tool: RemoteCommandTemplate.RemoteTool
    let onRetry: () -> Void
    let onCopy: () -> Void
    @State private var copied = false
    @State private var copiedResetTask: Task<Void, Never>?

    var body: some View {
        SectionCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.callout)
                        .foregroundStyle(Palette.orange)
                    Text(L10n.t("远端缺少 ") + tool.displayName)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Palette.ink)
                }
                Text(L10n.t("端到端验证需要在服务器上运行 curl；缺少它时连接只能显示「未验证 ≠ 可用」。复制下方指引安装后重试验证。"))
                    .font(.footnote)
                    .foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        onCopy()
                        copiedResetTask?.cancel()
                        copied = true
                        copiedResetTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            guard !Task.isCancelled else { return }
                            copied = false
                        }
                    } label: {
                        Label(
                            copied ? L10n.t("已复制指引") : L10n.t("复制安装指引"),
                            systemImage: copied ? "checkmark" : "doc.on.doc"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    Button {
                        onRetry()
                    } label: {
                        Label(L10n.t("已安装，重试验证"), systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.bordered)
                }
            }
        }
        .onDisappear { copiedResetTask?.cancel() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("远端缺少 ") + tool.displayName)
    }
}
