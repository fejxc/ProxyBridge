import SwiftUI
import AppKit

/// 服务器编辑表单（设置窗口「服务器」Tab，对应原型 tab-servers）。
/// 外层管理草稿生命周期（新建/切换/保存/删除），内层表单只读写 Binding。
@MainActor
struct ServerEditorView: View {
    @Environment(AppViewModel.self) private var model

    /// 草稿与基线存放在 ProfileManager（C2：设置窗关闭销毁视图 @State，
    /// 重开窗口不得静默重置未保存修改），此处只做绑定与窗口本地呈现状态。
    @State private var showUnsavedBanner = false
    /// 钥匙串查询结果的视图层缓存：hasStoredPassword 直连 SecItemCopyMatching，
    /// 若在 body 里调用，表单每敲一个键就会查询一次；改为只在会改变其真值的
    /// 时点（装载草稿 / 保存 / 忘记密码）刷新。
    @State private var draftHasStoredPassword = false
    /// 上游代理密码钥匙串状态的视图层缓存（刷新时机同 SSH 密码标记）。
    @State private var draftHasStoredUpstreamPassword = false

    var body: some View {
        Group {
            if model.editorDraft != nil {
                editorForm
            } else {
                emptyPane
            }
        }
        .sheet(isPresented: Binding(
            get: { model.sshConfigImportEntries != nil },
            set: { if !$0 { model.sshConfigImportEntries = nil } }
        )) {
            if let entries = model.sshConfigImportEntries {
                SSHConfigImportSheet(entries: entries)
            }
        }
        .task(id: editSourceId) {
            if !model.editorIsNewDraft && model.editorDraft?.id != model.currentProfileId {
                model.reloadEditorDraftFromCurrent()
            }
            if showUnsavedProtection, let current = model.editorDraft, let baseline = model.editorDraftBaseline,
               current != baseline {
                // 保留用户正在编辑的草稿，改为提示；绝不静默丢弃（含窗口重开后的恢复）
                showUnsavedBanner = true
            } else {
                showUnsavedBanner = false
                model.reloadEditorDraftFromCurrent()
            }
            refreshStoredPasswordFlag()
            refreshUpstreamSecretFlag()
        }
    }

    /// 未保存保护仅在「编辑已有服务器」时启用；新建草稿本身就是临时的。
    private var showUnsavedProtection: Bool { !model.editorIsNewDraft }

    private var emptyPane: some View {
        SectionCard {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.t("未选择服务器"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.ink)
                Text(L10n.t("添加一台服务器开始使用：填写名称、SSH 主机、端口、用户名即可（首次连接时可在应用内核对并信任主机指纹，也可在终端先 ssh 一次）。"))
                    .font(.subheadline)
                    .foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        model.requestCreateProfile()
                    } label: {
                        Label(L10n.t("添加服务器"), systemImage: "plus")
                    }
                    .controlSize(.regular)
                    .buttonStyle(.borderedProminent)
                    Button {
                        model.sshConfigImportEntries = model.availableSSHConfigEntries()
                    } label: {
                        Label(L10n.t("从 ~/.ssh/config 导入"), systemImage: "square.and.arrow.down.on.square")
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
    }

    private var editorForm: some View {
        let draftBinding = Binding<ServerProfile>(
            get: { model.editorDraft ?? .placeholder },
            set: { model.editorDraft = $0 }
        )
        return VStack(alignment: .leading, spacing: 16) {
            if showUnsavedBanner {
                // 分段拼接让英文模式可翻译（含插值的整句无法进词典；「」引号同样词典化）
                InfoBlock(text: L10n.t("正在编辑「") + draftBinding.wrappedValue.name
                    + L10n.t("」的未保存修改：这些修改尚未写入磁盘。切换左侧服务器或关闭设置窗口都不会丢弃它们，但当前显示的是草稿而非已保存配置。"))
            }
            ServerEditorForm(
                profile: draftBinding,
                baseline: model.editorDraftBaseline,
                isNew: model.editorIsNewDraft,
                snapshotPhase: model.snapshots[draftBinding.wrappedValue.id]?.phase,
                hasStoredPassword: draftHasStoredPassword,
                hasStoredUpstreamPassword: draftHasStoredUpstreamPassword,
                onForgetStoredPassword: {
                    // 草稿可能不是当前选中的服务器（未保存横幅状态）：
                    // 必须按草稿 id 删凭据，否则会删掉另一台服务器的密码
                    model.forgetStoredPassword(for: draftBinding.wrappedValue.id)
                    refreshStoredPasswordFlag()
                },
                onSave: { profile, secretAction in
                    // 先归一化用户名（trim），再校验；密码走钥匙串闭包，不进 profile
                    var normalized = profile
                    normalized.upstreamAuthUsername = ServerProfile.normalizedUpstreamUsername(normalized.upstreamAuthUsername)
                    guard ServerProfileRule.validate(normalized).isValid else { return false }
                    if model.saveDraftProfile(normalized) {
                        model.applyUpstreamSecret(for: normalized.id, action: secretAction)
                        self.showUnsavedBanner = false
                        self.refreshStoredPasswordFlag()
                        refreshUpstreamSecretFlag()
                        return true
                    }
                    return false
                },
                onRevert: {
                    model.revertDraft()
                    self.showUnsavedBanner = false
                },
                onDiscard: {
                    model.discardDraft()
                },
                onDelete: { profile in
                    model.deleteProfile(profile.id)
                }
            )
            .id(editSourceId)
        }
    }

    private var editSourceId: String {
        if model.editorIsNewDraft { return "new" }
        return model.currentProfileId?.uuidString ?? "none"
    }

    private func refreshStoredPasswordFlag() {
        draftHasStoredPassword = model.editorDraft.map { model.hasStoredPassword(for: $0.id) } ?? false
    }

    private func refreshUpstreamSecretFlag() {
        draftHasStoredUpstreamPassword = model.editorDraft.map { model.hasUpstreamPassword(for: $0.id) } ?? false
    }
}

extension ServerProfile {
    /// 绑定兜底值（表单只在 draft != nil 时渲染，正常不会用到）。
    static let placeholder = ServerProfile(
        name: "", host: "", sshPort: 22, username: "", remotePort: 17891
    )
}

/// ~/.ssh/config 导入面板（P2）：列出可导入条目，勾选后创建服务器配置。
/// 只读取 HostName / Port / User / IdentityFile（Include 已展开），其他指令不迁移。
/// 面板呈现状态在 AppViewModel.sshConfigImportEntries：概览页空状态与服务器编辑页共用。
@MainActor
struct SSHConfigImportSheet: View {
    @Environment(AppViewModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let entries: [SSHConfigEntry]
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("从 ~/.ssh/config 导入"))
                .font(.title3.bold())
                .foregroundStyle(Palette.ink)
            Text(L10n.t("仅读取 HostName / Port / User / IdentityFile；导入后可再编辑。与既有配置同主机、同端口、同用户名的条目自动跳过。"))
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(entries) { entry in
                        Button {
                            if selected.contains(entry.alias) { selected.remove(entry.alias) }
                            else { selected.insert(entry.alias) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected.contains(entry.alias) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(entry.alias) ? Palette.blue : Palette.muted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.alias)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(Palette.ink)
                                    MonoText(
                                        text: "\(entry.hostName ?? entry.alias):\(entry.port ?? 22)" +
                                            (entry.user.map { " · \($0)" } ?? "") +
                                            (entry.identityFile.map { " · \($0)" } ?? ""),
                                        size: 10
                                    )
                                    .foregroundStyle(Palette.muted)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .background(Palette.softFill)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 260)
            HStack {
                Button(L10n.t("全选")) {
                    selected = Set(entries.map(\.alias))
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.t("取消")) { dismiss() }
                    .buttonStyle(.bordered)
                Button(L10n.t("导入选中（") + "\(selected.count)" + L10n.t("）")) {
                    let picked = entries.filter { selected.contains($0.alias) }
                    _ = model.importSSHConfigEntries(picked)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 460)
        .onAppear { selected = Set(entries.map(\.alias)) } // 默认全选
    }
}

/// 表单主体。
@MainActor
struct ServerEditorForm: View {
    @Binding var profile: ServerProfile
    let baseline: ServerProfile?
    let isNew: Bool
    let snapshotPhase: TunnelPhase?
    let hasStoredPassword: Bool
    let hasStoredUpstreamPassword: Bool
    let onForgetStoredPassword: () -> Void
    let onSave: (ServerProfile, UpstreamSecretAction) -> Bool
    let onRevert: () -> Void
    let onDiscard: () -> Void
    let onDelete: (ServerProfile) -> Void

    @State private var confirmDelete = false
    /// 高级配置（反向代理与端口）默认折叠：首次使用只关注基础五项；
    /// 校验出现错误时强制展开，保证报错字段可见。手动展开后即使错误清空也保持展开。
    @State private var advancedExpanded = false
    /// 上游代理密码：只在表单内存中，保存时经闭包写入钥匙串（不进 profile/配置文件）。
    @State private var upstreamPassword = ""
    @State private var savedConfirmation = false
    @State private var savedResetTask: Task<Void, Never>?

    private var validation: ProfileValidation { ServerProfileRule.validate(profile) }

    private var hasUnsavedChanges: Bool {
        isNew || (baseline.map { profile != $0 } ?? false) || !upstreamPassword.isEmpty
    }

    private var upstreamAuthEnabled: Bool { profile.upstreamAuthUsername != nil }

    /// 上游认证用户名的表单级校验（字符集错误由 ServerProfileRule.validate 呈现）。
    private var upstreamUsernameError: String? {
        guard upstreamAuthEnabled else { return nil }
        let name = (profile.upstreamAuthUsername ?? "").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "请填写认证用户名" : nil
    }

    /// 上游密码表单级校验（RFC1929 上限 255 字节；换行/NUL 无法进报文与 curl 配置）。
    private var upstreamPasswordError: String? {
        guard upstreamAuthEnabled, !upstreamPassword.isEmpty else { return nil }
        if upstreamPassword.utf8.count > 255 { return "上游代理密码最多 255 字节（SOCKS5 认证上限）" }
        if upstreamPassword.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\u{0}" }) { return "密码不能包含换行或空字符" }
        return nil
    }

    /// 保存时的钥匙串意图：关认证=清除；留空=保持已存密码；输入=覆盖。
    private var upstreamSecretAction: UpstreamSecretAction {
        guard upstreamAuthEnabled else { return .clear }
        if upstreamPassword.isEmpty { return .keep }
        return .set(upstreamPassword)
    }

    private var needsReconnect: Bool {
        snapshotPhase == .connected || snapshotPhase == .degraded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if needsReconnect && !isNew {
                InfoBlock(text: "此服务器当前有活跃连接：修改主机 / 端口 / 认证 / 远程监听端口后，需断开并重连才能生效（旧隧道仍按旧配置运行）。")
            }

            GroupBox(L10n.t("基本信息")) {
                VStack(spacing: 14) {
                    FormRow(label: "服务器名称", help: "1–40 字符，用于识别") {
                        TextField(L10n.t("例如：实验室 GPU 服务器"), text: $profile.name)
                    }
                    FormRow(label: "SSH 主机", help: "IP 或域名；支持 IPv6 字面量（如 2001:db8::1，方括号输入会自动剥除）") {
                        // [v6] 括号归一发生在模型层（ServerProfile.normalizedHost），
                        // 闭合的瞬间表单即显示剥括号后的规范形式
                        TextField(L10n.t("10.x.x.x、example.com 或 2001:db8::1"), text: $profile.host)
                            .autocorrectionDisabled()
                    }
                    FormRow(label: "SSH 端口") {
                        PortField(value: $profile.sshPort, prompt: "SSH 端口")
                    }
                    FormRow(label: "用户名") {
                        TextField(L10n.t("SSH 用户名"), text: $profile.username)
                            .autocorrectionDisabled()
                    }
                    FormRow(label: L10n.t("认证方式")) {
                        Picker(L10n.t("认证方式"), selection: $profile.authMode) {
                            ForEach(AuthenticationMode.allCases, id: \.self) { mode in
                                Text(L10n.t(mode.displayName)).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    if profile.authMode == .password {
                        FormRow(label: "SSH 密码", help: nil) {
                            VStack(alignment: .leading, spacing: 8) {
                                InfoBlock(text: "连接时会在面板中请求输入密码。勾选「记住密码」后密码存入本机钥匙串（系统加密存储），绝不写入 profiles.json 或日志；认证失败会自动清除已存密码。")
                                Toggle(L10n.t("记住密码（存入本机钥匙串）"), isOn: Binding(
                                    get: { profile.rememberPassword },
                                    set: { on in
                                        profile.rememberPassword = on
                                        if !on { onForgetStoredPassword() }
                                    }
                                ))
                                .toggleStyle(.checkbox)
                                .font(.subheadline)
                                if hasStoredPassword {
                                    HStack(spacing: 8) {
                                        Label(L10n.t("已记住密码（本机钥匙串）"), systemImage: "checkmark.seal.fill")
                                            .font(.subheadline)
                                            .foregroundStyle(Palette.green)
                                        Button(L10n.t("忘记密码")) {
                                            onForgetStoredPassword()
                                        }
                                        .buttonStyle(.link)
                                        .font(.subheadline)
                                    }
                                }
                            }
                        }
                    }
                    if profile.authMode == .identityFile {
                        FormRow(label: "密钥路径", help: "仅引用本机私钥文件路径；不读取、不上传、不保存密钥内容。") {
                            HStack(spacing: 8) {
                                TextField("~/.ssh/id_ed25519", text: Binding(
                                    get: { profile.identityFilePath ?? "" },
                                    set: { profile.identityFilePath = $0.isEmpty ? nil : $0 }
                                ))
                                .autocorrectionDisabled()
                                Button(L10n.t("浏览…")) { browseKeyFile() }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }

            GroupBox(L10n.t("连接与自愈")) {
                VStack(spacing: 12) {
                    FormRow(label: "自动重连") {
                        Toggle(L10n.t("网络波动时自动恢复 SSH 连接"), isOn: $profile.reconnectEnabled)
                            .controlSize(.small)
                    }
                    FormRow(label: "自动修复",
                            help: "连接还在但业务通路反复失败（如探测多次超时）时，自动重建隧道尝试修复。与上面的自动重连相互独立：关闭自动重连后本开关仍然生效。") {
                        Toggle(L10n.t("业务通路反复失败时自动重建隧道"), isOn: $profile.autoRepairEnabled)
                            .controlSize(.small)
                    }
                    FormRow(label: "启动后连接") {
                        Toggle(L10n.t("App 启动后，自动连接此服务器"), isOn: $profile.connectAtLaunch)
                            .controlSize(.small)
                    }
                }
            }

            // 高级层：反向代理与端口设置。折叠态由状态标签解释实际模式，
            // 校验或上游凭据出错时强制展开（binding get 端兜底），避免报错字段被藏起。
            GroupBox {
                DisclosureGroup(
                    isExpanded: Binding(
                        get: {
                            advancedExpanded || !validation.errors.isEmpty
                                || upstreamUsernameError != nil || upstreamPasswordError != nil
                        },
                        set: { advancedExpanded = $0 }
                    )
                ) {
                VStack(spacing: 14) {
                    FormRow(label: L10n.t("连接模式"), help: "自动模式优先使用真实验证通过的本地代理，否则切换到 OpenSSH 动态 SOCKS5。") {
                        Picker(L10n.t("连接模式"), selection: $profile.connectionMode) {
                            ForEach(ConnectionMode.allCases, id: \.self) { mode in
                                Text(L10n.t(mode.displayName)).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(minWidth: 190, alignment: .leading)
                    }
                    if profile.connectionMode != .reverseDynamic {
                        FormRow(label: "静态转发端口", help: "Linux 127.0.0.1:<端口> 会转发到 Mac 上已验证的 HTTP、SOCKS5 或 Mixed 入口。") {
                            loopbackPortField($profile.remotePort, prompt: "HTTP/SOCKS 端口")
                        }
                    }
                    if profile.connectionMode != .staticForward {
                        FormRow(label: "动态 SOCKS5 端口", help: "OpenSSH 原生反向动态转发；不需要 Mac 本地代理端口，只支持 TCP。") {
                            loopbackPortField($profile.remoteSocksPort, prompt: "SOCKS5 端口")
                        }
                    }
                    FormRow(label: L10n.t("HTTP 兼容入口"), help: "默认在 Linux 127.0.0.1:7890 提供 Codex HTTP_PROXY/HTTPS_PROXY；由 App 在 Mac 侧实现 HTTP 代理语义，服务器零依赖（无需安装 Privoxy）。不会安装软件或修改系统配置。") {
                        VStack(alignment: .leading, spacing: 7) {
                            Toggle(L10n.t("提供 HTTP 入口（Codex 继续使用 7890）"), isOn: $profile.httpAdapterEnabled)
                                .controlSize(.small)
                            if profile.httpAdapterEnabled {
                                loopbackPortField($profile.remoteHTTPPort, prompt: "HTTP 端口")
                                Text(L10n.t("主路径验证通过后立即实测 HTTP CONNECT；入口异常时主路径不受影响。"))
                                    .font(.footnote)
                                    .foregroundStyle(Palette.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if profile.connectionMode != .reverseDynamic {
                        FormRow(label: "流量统计 Relay", help: "仅用于静态转发；动态 SOCKS5 的 SSH 业务流量不通过此 Relay 统计。") {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle(L10n.t("固定本地 Relay 端口"), isOn: Binding(get: { profile.relayPort != nil }, set: { profile.relayPort = $0 ? 17997 : nil }))
                            if profile.relayPort != nil {
                                PortField(value: Binding(get: { profile.relayPort ?? 17997 }, set: { profile.relayPort = $0 }), prompt: "Relay 端口")
                            }
                        }
                        }
                    }
                    FormRow(label: L10n.t("首选协议"), help: "自动检测模式下优先采用该协议的实测结果；手动模式以手动端点为准。") {
                        Picker(L10n.t("首选协议"), selection: $profile.preferredProtocol) {
                            Text("HTTP").tag(ProxyProtocol.http)
                            Text("SOCKS5").tag(ProxyProtocol.socks5)
                        }
                        .pickerStyle(.segmented)
                        .frame(minWidth: 180)
                    }
                    FormRow(label: L10n.t("上游代理认证"), help: "本地代理客户端开启认证时填写。用户名存入服务器配置，密码存 macOS 钥匙串（不进配置文件与日志）；HTTP 兼容入口与连接探测会代答认证。静态直通（关闭 HTTP 入口）不代答，需 Linux 侧自带凭据。") {
                        VStack(alignment: .leading, spacing: 7) {
                            Toggle(L10n.t("本地代理需要认证"), isOn: Binding(
                                get: { upstreamAuthEnabled },
                                set: { enabled in
                                    profile.upstreamAuthUsername = enabled ? "" : nil
                                    if !enabled { upstreamPassword = "" }
                                }
                            )).controlSize(.small)
                            if upstreamAuthEnabled {
                                TextField(L10n.t("认证用户名"), text: Binding(
                                    get: { profile.upstreamAuthUsername ?? "" },
                                    set: { profile.upstreamAuthUsername = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 220)
                                if let error = upstreamUsernameError {
                                    Text(L10n.t(error)).font(.footnote).foregroundStyle(Palette.red)
                                }
                                SecureField(
                                    hasStoredUpstreamPassword ? L10n.t("已存于钥匙串（留空保持不变）") : L10n.t("认证密码"),
                                    text: $upstreamPassword
                                )
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 220)
                                if let error = upstreamPasswordError {
                                    Text(L10n.t(error)).font(.footnote).foregroundStyle(Palette.red)
                                }
                            }
                        }
                    }
                    FormRow(label: "业务验证目标",
                            help: "远端「已连接」结论基于对该目标的真实请求。留空使用默认目标 api.openai.com；填写你实际要用的服务地址（如 https://api.anthropic.com），验证通过才代表该业务可达。") {
                        TextField(L10n.t("https://（可选）"), text: Binding(
                            get: { profile.probeTargetURL ?? "" },
                            set: { profile.probeTargetURL = $0.isEmpty ? nil : $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 300)
                    }
                }
                .padding(.top, 12)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("反向代理与端口设置"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Palette.ink)
                        Text(proxySummary)
                            .font(.footnote)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                            .help(proxySummary)
                    }
                }
            }

            InfoBlock(text: "注意：在共享 Linux 服务器上，即使只监听 127.0.0.1，同一服务器的其他本地用户进程也可能访问该端口。")

            if !validation.errors.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(validation.errors, id: \.self) { err in
                        Label(L10n.t(err), systemImage: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Palette.red)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(L10n.t("校验错误：") + validation.errors.map { L10n.t($0) }.joined(separator: "；"))
            }
            if !validation.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(validation.warnings, id: \.self) { warn in
                        Label(L10n.t(warn), systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Palette.orange)
                    }
                }
            }

            HStack(spacing: 10) {
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Text(L10n.t("删除配置"))
                }
                .controlSize(.large)
                .disabled(isNew)
                .confirmationDialog(
                    L10n.t("确定删除服务器「") + profile.name + L10n.t("」？"),
                    isPresented: $confirmDelete,
                    titleVisibility: .visible
                ) {
                    Button(L10n.t("删除（不可撤销）"), role: .destructive) { onDelete(profile) }
                    Button(L10n.t("取消"), role: .cancel) {}
                }

                Spacer()
                if savedConfirmation {
                    Label(L10n.t("已保存"), systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Palette.green)
                }
                if isNew {
                    Button(L10n.t("放弃")) { onDiscard() }
                        .controlSize(.large)
                } else if hasUnsavedChanges {
                    Button(L10n.t("还原修改")) {
                        upstreamPassword = ""
                        onRevert()
                    }
                    .controlSize(.large)
                }
                Button {
                    if onSave(profile, upstreamSecretAction) {
                        upstreamPassword = ""
                        triggerSavedConfirmation()
                    }
                } label: {
                    Text(L10n.t("保存更改"))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!validation.isValid || upstreamUsernameError != nil || upstreamPasswordError != nil || (!isNew && !hasUnsavedChanges))
                .keyboardShortcut(.defaultAction)
            }
        }
        .onDisappear { savedResetTask?.cancel() }
    }

    private func triggerSavedConfirmation() {
        savedResetTask?.cancel()
        savedConfirmation = true
        savedResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            savedConfirmation = false
        }
    }

    private var proxySummary: String {
        switch profile.connectionMode {
        case .automatic:
            if profile.proxySelectionMode == .manual, let ep = profile.manualEndpoint {
                return L10n.t("自动：先验证手动入口 ") + "\(ep.displayEndpoint) · \(ep.protocol.displayName)" + L10n.t("，失败后使用动态 SOCKS5")
            }
            return L10n.t("自动：优先实测本地入口；无可用入口时切换动态 SOCKS5")
        case .staticForward:
            if profile.proxySelectionMode == .manual, let ep = profile.manualEndpoint {
                return L10n.t("静态转发 · ") + "\(ep.displayEndpoint) · \(ep.protocol.displayName)"
            }
            return L10n.t("静态转发 · 连接前验证系统/环境代理入口")
        case .reverseDynamic:
            return L10n.t("动态 SOCKS5 · 使用 Mac 网络栈 · 不需要本地代理端口")
        }
    }

    private func loopbackPortField(_ value: Binding<Int>, prompt: String) -> some View {
        HStack(spacing: 8) {
            MonoText(text: "127.0.0.1 :", size: 12)
                .foregroundStyle(Palette.muted)
            PortField(value: value, prompt: prompt)
            MetaLine(text: "仅本机回环")
        }
    }

    private func browseKeyFile() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("选择私钥文件")
        panel.message = L10n.t("仅保存文件路径引用，不读取密钥内容")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: NSString(string: "~/.ssh").expandingTildeInPath)
        if panel.runModal() == .OK, let url = panel.url {
            profile.identityFilePath = url.path
        }
    }
}

/// 端口输入框：数字、等宽。
@MainActor
struct PortField: View {
    @Binding var value: Int
    var prompt: String

    var body: some View {
        TextField(L10n.t(prompt), value: $value, format: .number)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 110)
            .monospacedDigit()
    }
}
