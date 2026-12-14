import Foundation

/// 从当前配置与快照派生展示状态，供菜单栏和设置窗口共用。
extension AppViewModel {
    // MARK: - 派生状态

    var currentProfile: ServerProfile? {
        profiles.first { $0.id == currentProfileId }
    }

    var currentSnapshot: TunnelSnapshot {
        guard let id = currentProfileId, let snap = snapshots[id] else {
            return TunnelSnapshot(profileId: UUID(), phase: .idle, localProxyVerified: nil,
                                  sshProcessRunning: false, remoteProbeVerified: nil,
                                  lastRemoteProbeAt: nil, humanReadableDetail: "未配置服务器")
        }
        return snap
    }

    /// 菜单栏面板主状态（无配置时给出引导文案）。
    var overallPresentation: StatusPresentation {
        if profiles.isEmpty {
            return StatusPresentation(title: L10n.t("未配置"), detail: L10n.t("打开设置添加第一台服务器"), tone: .gray)
        }
        return TunnelStatusPresentation.overall(for: currentSnapshot)
    }

    var healthTriad: (local: HealthCheckDisplay, ssh: HealthCheckDisplay, remote: HealthCheckDisplay) {
        TunnelStatusPresentation.healthTriad(for: currentSnapshot)
    }

    /// 当前是否按动态 SOCKS5 语义展示：快照生效模式优先，未生效时看配置意图。
    /// 面板与概览页共用，避免两处对「动态 / 静态」的判断分叉。
    var displaysDynamicMode: Bool {
        if currentSnapshot.effectiveMode == .reverseDynamic { return true }
        if currentSnapshot.effectiveMode == .staticForward { return false }
        return currentProfile?.connectionMode == .reverseDynamic
    }

    /// 健康检查行装配：标题即 UI 行标题，摘要折叠与展开行共用同一份数据。
    /// 顺序固定：本地(Mac 出口) / SSH 隧道 / 远端(/HTTP 兼容入口)。
    var healthCheckRows: [(title: String, display: HealthCheckDisplay)] {
        let triad = healthTriad
        let dynamic = displaysDynamicMode
        var rows = [
            (title: dynamic ? L10n.t("Mac 网络出口") : L10n.t("本地代理"), display: triad.local),
            (title: L10n.t("SSH 隧道"), display: triad.ssh),
            (title: dynamic ? L10n.t("远端 SOCKS5") : L10n.t("远端代理"), display: triad.remote)
        ]
        if dynamic, currentProfile?.httpAdapterEnabled == true {
            rows.append((title: L10n.t("HTTP 兼容入口"), display: httpAdapterHealthDisplay))
        }
        return rows
    }

    /// 健康摘要行：全过折叠为一行；unknown 如实计数；失败置位展开并点名。
    var healthSummary: HealthSummaryPresentation {
        TunnelStatusPresentation.healthSummary(
            checks: healthCheckRows,
            lastVerifiedAt: currentSnapshot.lastRemoteProbeAt
        )
    }

    /// HTTP 兼容入口的健康三态（快照 idle 时视为尚未开始）。
    var httpAdapterHealthDisplay: HealthCheckDisplay {
        if currentSnapshot.phase == .idle { return .unknown }
        switch currentSnapshot.httpAdapterStatus {
        case .verified: return .ok
        case .unavailable: return .failed
        case .notRequested, .checking, .running: return .unknown
        }
    }

    /// 健康行详情文案：菜单栏展开行与概览页共用。index 与 healthCheckRows 顺序一致。
    func healthRowDetail(index: Int, display: HealthCheckDisplay) -> String {
        switch index {
        case 0: return localHealthDetail(display)
        case 1: return sshHealthDetail(display)
        case 2: return remoteHealthDetail(display)
        default: return httpAdapterHealthDetail
        }
    }

    private func localHealthDetail(_ display: HealthCheckDisplay) -> String {
        if displaysDynamicMode {
            switch display {
            case .ok: return L10n.t("经远端 SOCKS5 请求验证 Mac 当前网络出站；Clash 节点尚未确认")
            case .unknown: return L10n.t("尚未通过远端请求验证 Mac 出站")
            case .failed: return L10n.t("经 SSH 反向 SOCKS5 的公网请求失败")
            }
        }
        switch display {
        case .ok: return L10n.t("本地代理已通过协议验证")
        case .unknown: return L10n.t("尚未验证本地代理可用性")
        case .failed: return L10n.t("本地代理验证失败：请确认代理已启动或改用手动配置")
        }
    }

    private func sshHealthDetail(_ display: HealthCheckDisplay) -> String {
        switch display {
        case .ok:
            return L10n.t("隧道运行中")
        case .unknown: return L10n.t("正在建立 SSH 连接…")
        case .failed: return currentSnapshot.phase == .authRequired
            ? L10n.t("需要核对服务器指纹或 SSH 身份验证")
            : L10n.t("SSH 未连接")
        }
    }

    /// 当前远端验证实际使用的目标 host（业务目标或默认 api.openai.com）。
    private var probeTargetHost: String {
        if let raw = currentProfile?.probeTargetURL,
           let url = URL(string: raw), let host = url.host {
            return host
        }
        return "api.openai.com"
    }

    private func remoteHealthDetail(_ display: HealthCheckDisplay) -> String {
        switch display {
        case .ok:
            let suffix = L10n.t("（仅代表该目标可达）")
            return displaysDynamicMode
                ? L10n.t("Linux SOCKS5 已通过远端 HTTPS 请求验证") + " → \(probeTargetHost)" + suffix
                : L10n.t("远端代理端到端验证通过") + " → \(probeTargetHost)" + suffix
        case .unknown: return displaysDynamicMode ? L10n.t("Linux SOCKS5 尚未验证") : L10n.t("远端代理未验证（未验证 ≠ 可用）")
        case .failed: return L10n.t("远端验证失败，请查看日志定位原因")
        }
    }

    private var httpAdapterHealthDetail: String {
        currentSnapshot.httpAdapterDetail ?? L10n.t("等待 SOCKS5 验活后检查 HTTP CONNECT 入口")
    }

    /// 当前应使用的本地代理端点描述（面板「本地代理」行）。
    var resolvedEndpointDescription: String {
        guard let profile = currentProfile else { return "—" }
        if profile.connectionMode == .reverseDynamic {
            return L10n.t("动态 SOCKS5 · 不需要本地代理端口")
        }
        return EndpointResolver.describe(
            EndpointResolver.resolve(profile: profile, detection: detection),
            preferred: profile.preferredProtocol
        )
    }

    // MARK: - 多台活跃会话聚合（1.11.0）

    /// 多台活跃会话的聚合呈现：菜单栏图标与面板「其他在连」摘要行的单源。
    /// tone 复用 TunnelStatusPresentation.overall 的单台映射，不另立映射表。
    struct ActiveSessionDigest: Equatable {
        struct Item: Equatable, Identifiable {
            let id: UUID
            let name: String
            let tone: StatusTone
        }
        /// 活跃会话总数（含当前选中）。
        let activeCount: Int
        /// 除当前选中外的活跃会话（面板摘要行用），按 profile 列表序。
        let others: [Item]
        /// 全部活跃会话中注意度最高的 tone；活跃不足 2 台时为 nil（保持单台呈现不变）。
        let worstTone: StatusTone?
        /// 注意度最高的会话（无障碍标题用）。
        let worstItem: Item?
    }

    /// 活跃会话聚合：多台并行连接时，未选中服务器的故障也必须反映到菜单栏图标。
    /// 单台/零台活跃时 worstTone 为 nil，图标与无障碍标题维持既有单台行为。
    var activeSessionDigest: ActiveSessionDigest {
        let active = profiles.filter { tunnel.isActive(profileID: $0.id) }
        guard active.count >= 2 else {
            return ActiveSessionDigest(activeCount: active.count, others: [], worstTone: nil, worstItem: nil)
        }
        let items = active.map { profile in
            ActiveSessionDigest.Item(
                id: profile.id,
                name: profile.name,
                tone: TunnelStatusPresentation.overall(for: snapshots[profile.id] ?? TunnelSnapshot.idle(profile.id)).tone
            )
        }
        let worst = items.max { AppViewModel.toneAttentionRank($0.tone) < AppViewModel.toneAttentionRank($1.tone) }
        return ActiveSessionDigest(
            activeCount: items.count,
            others: items.filter { $0.id != currentProfileId },
            worstTone: worst?.tone,
            worstItem: worst
        )
    }

    /// 图标聚合的注意度序（低 → 高）：red 最需要注意；gray 不应出现在活跃会话，防御性排最低。
    static let toneAttentionOrder: [StatusTone] = [.gray, .green, .blue, .orange, .red]
    static func toneAttentionRank(_ tone: StatusTone) -> Int {
        toneAttentionOrder.firstIndex(of: tone) ?? 0
    }

    /// 菜单栏图标（SF Symbol，按色调区分）。多台活跃时取聚合最差 tone。
    var menuBarSymbolName: String {
        switch activeSessionDigest.worstTone ?? overallPresentation.tone {
        case .gray: return "arrow.left.arrow.right"
        case .blue: return "arrow.left.arrow.right.circle"
        case .green: return "arrow.left.arrow.right.circle.fill"
        case .orange: return "exclamationmark.arrow.circlepath"
        case .red: return "exclamationmark.triangle"
        }
    }

    /// 菜单栏图标无障碍标题：多台活跃时聚合描述，否则单台标题（既有行为）。
    var menuBarAccessibilityTitle: String {
        guard let worst = activeSessionDigest.worstItem else { return overallPresentation.title }
        return String(format: L10n.t("%d 台活跃，最需注意：%@"), activeSessionDigest.activeCount, worst.name)
    }

    /// 主按钮形态。
    enum PrimaryAction: Equatable {
        case connect          // 显示「连接」
        case disconnect       // 显示「断开连接」
        case busy(String)     // 禁用 + 转圈
    }

    var primaryAction: PrimaryAction {
        switch currentSnapshot.phase {
        case .idle, .error, .authRequired:
            return currentProfile == nil ? .busy(L10n.t("未选择服务器")) : .connect
        case .checking, .connecting, .reconnecting, .disconnecting:
            return .busy(L10n.t("处理中…"))
        case .connected, .degraded:
            return .disconnect
        }
    }
}
