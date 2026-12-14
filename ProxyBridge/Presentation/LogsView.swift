import SwiftUI

/// 「连接日志」Tab：按时间/级别/服务器筛选 + 关键词搜索；
/// 错误/警告行可展开查看完整内容与修复建议（长消息默认折叠）。
@MainActor
struct LogsView: View {
    @Environment(AppViewModel.self) private var model

    @State private var levelFilter: LogLevel?
    @State private var profileFilter: UUID?
    @State private var timeScope: TimeScope = .all
    @State private var searchText = ""
    /// 展开查看完整内容 / 修复建议的行（会话级视图状态，不持久化）。
    @State private var expandedIDs: Set<UUID> = []
    @State private var clearedNotice = false
    @State private var clearedResetTask: Task<Void, Never>?

    enum TimeScope: String, CaseIterable, Identifiable {
        case all, lastHour, last24Hours
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L10n.t("全部时间")
            case .lastHour: return L10n.t("近 1 小时")
            case .last24Hours: return L10n.t("近 24 小时")
            }
        }
        var cutoff: Date? {
            switch self {
            case .all: return nil
            case .lastHour: return Date().addingTimeInterval(-3_600)
            case .last24Hours: return Date().addingTimeInterval(-86_400)
            }
        }
    }

    /// 时间格式化器创建开销高，进程内缓存复用。
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var filteredEntries: [LogEntry] {
        let cutoff = timeScope.cutoff
        return model.logStore.entries.filter { entry in
            if let levelFilter, entry.level != levelFilter { return false }
            if let profileFilter, entry.profileId != profileFilter { return false }
            if let cutoff, entry.timestamp < cutoff { return false }
            if !searchText.isEmpty, !entry.message.localizedCaseInsensitiveContains(searchText) { return false }
            return true
        }
    }

    var body: some View {
        let filtered = filteredEntries
        VStack(alignment: .leading, spacing: 16) {
            // 第一行：筛选。搜索框弹性占满剩余宽度；窄窗口下筛选优先保住。
            HStack(spacing: 10) {
                Picker(L10n.t("时间"), selection: $timeScope) {
                    ForEach(TimeScope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                .frame(minWidth: 140)

                Picker(L10n.t("级别"), selection: $levelFilter) {
                    Text(L10n.t("全部级别")).tag(LogLevel?.none)
                    ForEach(LogLevel.allCases, id: \.self) { level in
                        Text(L10n.t(level.displayName)).tag(LogLevel?.some(level))
                    }
                }
                .frame(minWidth: 120)

                Picker(L10n.t("服务器"), selection: $profileFilter) {
                    Text(L10n.t("全部服务器")).tag(UUID?.none)
                    ForEach(model.profiles) { p in
                        Text(p.name).tag(UUID?.some(p.id))
                    }
                }
                .frame(minWidth: 150)

                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(Palette.muted)
                    TextField(L10n.t("搜索日志…"), text: $searchText)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Palette.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.t("清除搜索"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Palette.softFill, in: RoundedRectangle(cornerRadius: 6))
                .frame(minWidth: 190, maxWidth: .infinity)
            }

            // 第二行：操作按钮右对齐。四个按钮挤进筛选行会溢出窗口右缘（1.10.x 实况）。
            HStack(spacing: 10) {
                if let feedback = model.copyFeedbackMessage {
                    CopyFeedbackPill(text: feedback)
                } else if clearedNotice {
                    CopyFeedbackPill(text: "已清空视图（磁盘日志保留）")
                }
                Spacer(minLength: 0)

                Button {
                    model.copyLogsToPasteboard()
                } label: {
                    Label(model.settings.redactLogsOnCopy ? L10n.t("复制脱敏日志") : L10n.t("复制日志"),
                          systemImage: "doc.on.doc")
                }
                .help(L10n.t(model.settings.redactLogsOnCopy
                      ? "复制时再次遮挡 IPv4、用户@主机、密钥路径和凭据"
                      : "直接复制已保存的日志，保留入库时的遮挡"))

                Button {
                    model.revealLogFile()
                } label: {
                    Label(L10n.t("定位日志文件"), systemImage: "folder.magnifier")
                }
                .help(L10n.t("在 Finder 中打开 ~/Library/Logs/ProxyBridge/app.log；完整历史记录在磁盘上，重启不丢失"))

                Button {
                    model.exportDiagnosticsBundle()
                } label: {
                    Label(L10n.t("导出诊断包"), systemImage: "stethoscope")
                }
                .help(L10n.t("生成脱敏诊断文件（环境、连接状态、会话与磁盘日志末段），可直接附到 GitHub issue"))

                Button(role: .destructive) {
                    model.logStore.removeAll()
                    clearedResetTask?.cancel()
                    clearedNotice = true
                    clearedResetTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        guard !Task.isCancelled else { return }
                        clearedNotice = false
                    }
                } label: {
                    Label(L10n.t("清空"), systemImage: "trash")
                }
                .disabled(model.logStore.entries.isEmpty)
            }

            SectionCard(title: filtered.isEmpty
                        ? L10n.t("暂无匹配日志")
                        : String(format: L10n.t("最近活动（%d / %d 条）"), filtered.count, LogStore.capacity)) {
                if filtered.isEmpty {
                    emptyStateHint
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered) { entry in
                            logRow(entry)
                        }
                    }
                    .background(Palette.surface)
                }
            }

            InfoBlock(text: "日志入库前会过滤 ANSI 控制字符，并遮挡匹配的密钥路径、凭据、IPv4 和用户@主机。分享前请检查是否仍有敏感信息。")
        }
        .onDisappear { clearedResetTask?.cancel() }
    }

    /// 空态引导：说明可能是真的没有活动，也可能只是筛得太窄，各给一条出路。
    private var emptyStateHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(searchText.isEmpty && levelFilter == nil && profileFilter == nil && timeScope == .all
                 ? L10n.t("还没有日志。连接一台服务器后，事件与健康检查结果会显示在这里。")
                 : L10n.t("没有匹配的日志。试着放宽时间或级别筛选、清空搜索词，或选「全部服务器」。"))
                .font(.footnote)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            if searchText.isEmpty && levelFilter == nil && profileFilter == nil && timeScope == .all {
                Text(L10n.t("完整历史记录在磁盘上（日志页可定位），界面内最多保留 500 条。"))
                    .font(.caption2)
                    .foregroundStyle(Palette.muted.opacity(0.8))
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func logRow(_ entry: LogEntry) -> some View {
        let expanded = expandedIDs.contains(entry.id)
        let hint = entry.level == .error || entry.level == .warning
            ? LogDiagnostics.hint(for: entry.message)
            : nil
        let collapsible = LogDiagnostics.needsCollapse(entry.message) || hint != nil
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Palette.muted.opacity(0.8))
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.message)
                    .font(.callout)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(expanded ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if expanded, let hint {
                    hintBlock(hint, tone: levelColor(entry.level))
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                Circle()
                    .fill(levelColor(entry.level))
                    .frame(width: 6, height: 6)
                Text(L10n.t(entry.level.displayName))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(levelColor(entry.level))
            }
            if collapsible {
                Button {
                    if expanded { expandedIDs.remove(entry.id) } else { expandedIDs.insert(entry.id) }
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? L10n.t("收起详情") : L10n.t("查看详情与修复建议"))
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Palette.border.opacity(0.5))
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }

    /// 结论先行：一句标题 + 下一步动作，再谈细节。
    private func hintBlock(_ hint: LogDiagnostics.Hint, tone: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.caption)
                .foregroundStyle(tone)
            VStack(alignment: .leading, spacing: 2) {
                Text(hint.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(tone)
                Text(hint.suggestion)
                    .font(.footnote)
                    .foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.softFill.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(hint.title)，\(hint.suggestion)")
    }

    private func levelColor(_ level: LogLevel) -> Color {
        switch level {
        case .info: return Palette.muted
        case .success: return Palette.green
        case .warning: return Palette.orange
        case .error: return Palette.red
        }
    }
}
