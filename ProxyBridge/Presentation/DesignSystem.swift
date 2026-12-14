import SwiftUI
import AppKit

// MARK: - 设计令牌（Apple 原生语义：系统语义色 + 语义字阶）
//
// 颜色全部映射到系统语义色：自动跟随浅色/深色外观、增强对比度设置与系统强调色，
// 不再手工维护两套 hex。状态色用系统四色，与系统控件视觉一致；中性色对应
// label / secondaryLabel / separator / controlBackgroundColor 等系统语义。
//
// 字阶使用语义字阶（title3 / body / callout / subheadline / footnote / caption2），
// 不再手工指定字号——原生应用的字号是离散有节奏的，且语义字阶免费获得文本大小
// 偏好缩放。等宽数据（IP/端口）经 MonoText 保留参数化字号，属数据表格惯例。

enum Palette {
    // 状态色（系统四色）
    static let blue = Color(nsColor: .systemBlue)
    static let green = Color(nsColor: .systemGreen)
    static let orange = Color(nsColor: .systemOrange)
    static let red = Color(nsColor: .systemRed)
    // 中性色（系统语义色）
    static let ink = Color.primary
    static let muted = Color(nsColor: .secondaryLabelColor)
    static let background = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let border = Color(nsColor: .separatorColor)
    static let softFill = Color(nsColor: .quaternaryLabelColor)

    /// 状态色调 → 颜色。
    static func tone(_ tone: StatusTone) -> Color {
        switch tone {
        case .gray: return muted
        case .blue: return blue
        case .green: return green
        case .orange: return orange
        case .red: return red
        }
    }

    /// 自愈状态色：迁移 magpie Routing 面板的 wait/green/red 语义。
    static func recoveryTone(_ decision: TunnelRecoveryDecision) -> StatusTone {
        switch decision.state {
        case .scheduled, .executed: return .blue
        case .succeeded: return .green
        case .budgetExhausted: return .orange
        }
    }
}

// MARK: - 复用组件

/// 分区卡（系统设置的分组样式：控件底色 + 圆角，无描边——
/// 分组层次靠底色与间距表达，不靠线框叠加）。
@MainActor
struct SectionCard<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.ink)
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// 状态胶囊（颜色 + 文本，永远成对出现）。面板内只保留顶部一个。
@MainActor
struct StatusTag: View {
    let text: String
    let tone: StatusTone

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Palette.tone(tone))
                .frame(width: 7, height: 7)
            Text(text)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.tone(tone))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Palette.tone(tone).opacity(0.12))
        .clipShape(Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.t("状态：") + text)
    }
}

/// 元信息行（原 MiniBadge 胶囊的极简替代）：仅次级文本，状态语义由可选色点表达。
@MainActor
struct MetaLine: View {
    let text: String
    var tone: StatusTone? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let tone {
                Circle()
                    .fill(Palette.tone(tone))
                    .frame(width: 5, height: 5)
            }
            Text(L10n.t(text))
                .font(.caption2)
                .foregroundStyle(Palette.muted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 三层健康检查行（图标 + 主文案 + 次文案）。
@MainActor
struct HealthCheckRow: View {
    let title: String
    let display: HealthCheckDisplay
    let detail: String

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(fillColor)
                Image(systemName: display.symbolName)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Palette.ink)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Palette.muted)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)\(L10n.t("："))\(detail)")
    }

    private var fillColor: Color {
        switch display {
        case .ok: return Palette.green
        case .unknown: return Palette.orange
        case .failed: return Palette.red.opacity(0.75)
        }
    }
}

/// 表单行：左标签（+说明）贴左缘、右控件靠右的显式布局。
/// 不用 LabeledContent——macOS 上它把标签朝控件对齐，左边缘参差。
@MainActor
struct FormRow<Control: View>: View {
    let label: String
    var help: String? = nil
    @ViewBuilder var control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t(label))
                    .font(.callout)
                    .foregroundStyle(Palette.ink)
                if let help {
                    Text(L10n.t(help))
                        .font(.caption2)
                        .foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.vertical, 3)
    }
}

/// 等宽数字文本（IP/端口）。数据保留参数化字号（表格惯例），非展示文本。
@MainActor
struct MonoText: View {
    let text: String
    var weight: Font.Weight = .semibold
    var size: CGFloat = 12

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: weight, design: .monospaced))
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

/// 提示信息块（原型 infoBlock；柔和底色，无描边）。
@MainActor
struct InfoBlock: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.footnote)
            Text(L10n.t(text))
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Palette.muted)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.softFill)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

/// 剪贴板/保存瞬时确认标识（颜色 + 图标 + 文案，不占多行空间）。
@MainActor
struct CopyFeedbackPill: View {
    let text: String

    var body: some View {
        Label(L10n.t(text), systemImage: "checkmark.circle.fill")
            .font(.footnote.weight(.medium))
            .foregroundStyle(Palette.green)
            .lineLimit(1)
            .transition(.opacity)
    }
}

/// 服务器标题切换器：单台时仅静态标题；多台时内联弹出选择菜单，省去重复下拉框。
@MainActor
struct ServerTitleSwitcher: View {
    @Environment(AppViewModel.self) private var model
    var font: Font = .body.weight(.semibold)

    var body: some View {
        let name = model.currentProfile?.name ?? "—"
        if model.profiles.count > 1 {
            Menu {
                Picker(L10n.t("选择服务器"), selection: Binding(
                    get: { model.currentProfileId },
                    set: { if let id = $0 { model.selectProfile(id) } }
                )) {
                    ForEach(model.profiles) { profile in
                        Text(menuTitle(for: profile))
                            .tag(Optional(profile.id))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack(spacing: 5) {
                    Text(name)
                        .font(font)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.muted)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel(L10n.t("选择当前服务器"))
        } else {
            Text(name)
                .font(font)
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func menuTitle(for profile: ServerProfile) -> String {
        guard let snap = model.snapshots[profile.id], snap.phase != .idle else {
            return profile.name
        }
        return "\(profile.name)（\(TunnelStatusPresentation.overall(for: snap).title)）"
    }
}

// MARK: - 共享：主操作按钮 / 复制命令菜单 / 流量统计卡
//
// 菜单栏面板与概览页共用（此前两处各有一份逐行重复的实现，
// 任何交互调整都要同步改两处且极易漏）。

extension AppViewModel {
    /// 当前服务器的流量累计（上传+下载）；无数据返回 nil。
    /// 菜单栏与概览页的 TrafficStatsView.lifetimeTotal 共用。
    var currentProfileLifetimeTotalBytes: UInt64? {
        guard let profile = currentProfile, trafficTotals.hasData(for: profile.id) else { return nil }
        let totals = trafficTotals.totals(for: profile.id)
        return totals.uploadBytes + totals.downloadBytes
    }
}

/// 主操作按钮：连接 / 断开 / 忙碌占位（菜单栏与概览页共用）。
struct PrimaryActionButton: View {
    @Bindable var model: AppViewModel

    var body: some View {
        switch model.primaryAction {
        case .connect:
            Button {
                model.connect()
            } label: {
                Label(L10n.t("连接服务器"), systemImage: "arrow.up.forward")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
        case .disconnect:
            Button(role: .destructive) {
                model.disconnect()
            } label: {
                Label(L10n.t("断开连接"), systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.bordered)
        case .busy(let text):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(text).font(.callout)
            }
            .frame(maxWidth: .infinity)
            .controlSize(.large)
        }
    }
}

/// 「复制 Linux 命令」菜单 + 复制反馈 + 查看日志入口（菜单栏与概览页共用）。
/// onOpenLogs：打开日志设置的回调——菜单栏需先激活应用（无 Dock 图标），
/// 概览页直接打开设置窗口，行为差异由调用方注入。
struct RemoteCommandLinksRow: View {
    @Bindable var model: AppViewModel
    var onOpenLogs: () -> Void

    var body: some View {
        HStack {
            Menu {
                Button(L10n.t("完整环境变量示例")) { model.copyRemoteCommandToPasteboard() }
                if model.remoteSOCKSProbeText() != nil {
                    Button(L10n.t("SOCKS5 验收 curl")) { model.copyRemoteSOCKSProbeToPasteboard() }
                }
                if model.remoteHTTPCompatibilityText() != nil {
                    Button(L10n.t("HTTP_PROXY + CONNECT 验收")) { model.copyRemoteHTTPCompatibilityToPasteboard() }
                }
                if model.remoteToolHTTPEntry != nil {
                    Section(L10n.t("接入常用工具")) {
                        ForEach(RemoteCommandTemplate.ToolPreset.allCases) { preset in
                            Button(L10n.t(preset.menuTitle)) {
                                model.copyToolPresetToPasteboard(preset)
                            }
                        }
                    }
                }
            } label: {
                Label(L10n.t("复制 Linux 命令"), systemImage: "doc.on.doc")
                    .font(.footnote)
            }
            .menuStyle(.borderlessButton)
            .help(L10n.t("复制 Linux 侧使用命令（环境变量 / git / npm / pip / Docker）；不修改服务器配置"))
            if let feedback = model.copyFeedbackMessage {
                CopyFeedbackPill(text: feedback)
            }
            Spacer(minLength: 0)
            Button {
                onOpenLogs()
            } label: {
                Label(L10n.t("查看日志"), systemImage: "list.bullet.rectangle")
                    .font(.footnote)
            }
            .buttonStyle(.link)
        }
    }
}

/// 流量统计卡：仅静态转发模式渲染（动态 SOCKS5 无诚实数据源）。
/// 菜单栏面板（内嵌 SectionCard）与概览页（独立卡片）共用。
struct TrafficStatsSection: View {
    @Bindable var model: AppViewModel

    var body: some View {
        if !model.displaysDynamicMode, let profile = model.currentProfile {
            SectionCard {
                TrafficStatsView(
                    session: model.trafficStore.session(for: profile.id),
                    connected: model.currentSnapshot.sshProcessRunning &&
                        [.connected, .degraded].contains(model.currentSnapshot.phase),
                    lifetimeTotal: model.currentProfileLifetimeTotalBytes
                )
            }
        }
    }
}
