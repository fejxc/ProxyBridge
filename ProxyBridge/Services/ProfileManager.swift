import Foundation

/// 服务器配置的存储与生命周期（CRUD、校验、草稿态、~/.ssh/config 导入、落盘）。
/// 从 AppViewModel 拆出的自治组件：持有 profiles / currentProfileId / editorIsNewDraft，
/// 会话侧状态（快照、隧道偏好、通知、密码）经 attach 装配的闭包回调宿主，时序与拆分前一致。
@MainActor
@Observable
final class ProfileManager {
    // MARK: - 依赖（注入）

    private let profileStore: ProfileRepository
    private let logStore: LogStore

    init(profileStore: ProfileRepository, logStore: LogStore) {
        self.profileStore = profileStore
        self.logStore = logStore
    }

    /// 装配需要引用宿主 ViewModel 状态的闭包（init 阶段 self 尚不可捕获，故两段式）。
    /// 必须在 loadFromDisk 之前调用（AppViewModel 于 init 内装配）。
    func attach(
        snapshot: @escaping (UUID) -> TunnelSnapshot?,
        applySnapshot: @escaping (TunnelSnapshot) -> Void,
        updateReconnectPreference: @escaping (_ id: UUID, _ reconnectEnabled: Bool, _ rememberPassword: Bool) -> Void,
        updateAutoRepairPreference: @escaping (_ id: UUID, _ autoRepairEnabled: Bool) -> Void,
        onProfileAdded: @escaping (UUID) -> Void,
        onProfileRemoving: @escaping (UUID) -> Void
    ) {
        self.snapshot = snapshot
        self.applySnapshot = applySnapshot
        self.updateReconnectPreference = updateReconnectPreference
        self.updateAutoRepairPreference = updateAutoRepairPreference
        self.onProfileAdded = onProfileAdded
        self.onProfileRemoving = onProfileRemoving
    }

    private var snapshot: (UUID) -> TunnelSnapshot? = { _ in nil }
    private var applySnapshot: (TunnelSnapshot) -> Void = { _ in }
    private var updateReconnectPreference: (UUID, Bool, Bool) -> Void = { _, _, _ in }
    private var updateAutoRepairPreference: (UUID, Bool) -> Void = { _, _ in }
    private var onProfileAdded: (UUID) -> Void = { _ in }
    private var onProfileRemoving: (UUID) -> Void = { _ in }

    // MARK: - 状态

    private(set) var profiles: [ServerProfile] = []
    private(set) var currentProfileId: UUID?
    /// 默认服务器（启动时选中）；nil = 恢复上次使用的服务器。
    private(set) var defaultProfileId: UUID?
    /// 侧栏「添加服务器」置位的「新草稿」信号；编辑器据此本地建立未保存草稿。
    private(set) var editorIsNewDraft = false
    /// 编辑器草稿（C2，1.10.0 起）：草稿与基线上移到本组件——设置窗关闭会销毁视图的
    /// @State，此前重开窗口会静默重置用户未保存的修改；现在草稿随 App 状态存活，
    /// 重开窗口原样恢复（含未保存修改，编辑器以横幅提示）。
    /// setter 仅供编辑器 Binding 逐键写入；生命周期迁移一律走下方方法。
    var editorDraft: ServerProfile?
    /// 草稿对应的已保存基线（未保存变更检测）；新建草稿的基线即初始模板。
    private(set) var editorDraftBaseline: ServerProfile?
    /// 按服务器 ID 暂存的未保存草稿：切换左侧服务器时不丢弃编辑，也不会把表单卡在上一台。
    private var pendingDrafts: [UUID: ServerProfile] = [:]
    struct LoadResult: Sendable {
        let document: ProfilesDocument
        let diagnostics: [String]
        let corruptedCount: Int
    }

    var current: ServerProfile? {
        profiles.first { $0.id == currentProfileId }
    }

    func profile(id: UUID) -> ServerProfile? {
        profiles.first { $0.id == id }
    }

    // MARK: - 启动装载（两段式：后台 IO → 主线程续接）

    /// 第一段（可在后台线程调用）：纯磁盘 IO——读 profiles.json，整体损坏时
    /// 隔离备份。返回不可变结果，不触碰主线程状态、不写日志
    /// （LogStore 仅主线程）。
    nonisolated func loadDocumentFromDisk() -> LoadResult {
        var diagnostics: [String] = []
        var loaded: ProfilesDocument
        do {
            loaded = try profileStore.load()
            if profileStore.originalIsProtected {
                diagnostics.append("部分服务器条目无法备份，已加载可读配置并暂停覆盖原文件")
            }
        } catch ProfileRepositoryError.unsupportedVersion(let version) {
            diagnostics.append("profiles.json 使用更高版本（\(version)），已保留原文件并暂停写入，请升级应用")
            loaded = .empty()
        } catch ProfileRepositoryError.corrupted(let underlying) {
            do {
                let side = try profileStore.quarantineCorruptFile()
                diagnostics.append(
                    "配置文件无法解析（\(LogRedaction.sanitize(underlying))），已备份至 \(side.lastPathComponent) 并以空配置启动"
                )
            } catch {
                diagnostics.append("配置文件无法解析，且备份失败：\(error.localizedDescription)")
            }
            loaded = .empty()
        } catch {
            diagnostics.append("读取配置失败：\(error.localizedDescription)")
            loaded = .empty()
        }
        return LoadResult(document: loaded, diagnostics: diagnostics, corruptedCount: profileStore.originalIsProtected ? 0 : profileStore.lastLoadCorruptedEntryCount)
    }

    /// 第二段（必须主线程）：把后台装载结果应用到可变状态并如实写日志。
    /// 必须在 loadDocumentFromDisk 之后调用。
    func applyLoadedDocument(_ result: LoadResult) {
        let document = result.document
        let corruptedCount = result.corruptedCount
        for diagnostic in result.diagnostics {
            logStore.append(raw: diagnostic, level: .error)
        }
        if corruptedCount > 0 {
            logStore.append(
                raw: "\(corruptedCount) 个服务器条目无法解析，已隔离至 corrupt-profiles-*.json；其余配置照常加载",
                level: .warning
            )
        }
        profiles = document.profiles
        // 默认服务器优先：在册时启动选中它，否则恢复上次使用的服务器；
        // 默认指向已删除的服务器（手改文件等）时按无默认处理并丢弃
        if let def = document.defaultProfileId, profiles.contains(where: { $0.id == def }) {
            currentProfileId = def
            defaultProfileId = def
        } else {
            currentProfileId = document.currentProfileId ?? profiles.first?.id
            defaultProfileId = nil
        }
    }

    private let saveQueue = DispatchQueue(label: "dev.sunyun.ProxyBridge.profile-writes", qos: .utility)
    private var pendingDocument: ProfilesDocument?
    private var writeID = UUID()
    private var persistTask: Task<Void, Never>?

    private func persist() {
        let document = ProfilesDocument(
            schemaVersion: ProfilesDocument.currentSchemaVersion,
            profiles: profiles, currentProfileId: currentProfileId, defaultProfileId: defaultProfileId
        )
        let id = UUID()
        writeID = id
        pendingDocument = document
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.persistTask = nil
            self.saveQueue.async { [weak self, profileStore = self.profileStore] in
                do {
                    try profileStore.save(document)
                    DispatchQueue.main.async { [weak self] in
                        if self?.writeID == id { self?.pendingDocument = nil }
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        self?.logStore.append(raw: "保存配置失败：\(error.localizedDescription)", level: .error)
                    }
                }
            }
        }
    }

    /// 退出时只刷新有改动的文档，并排在已提交的后台写入之后。未装载时绝不写空配置。
    func flushPersist() {
        persistTask?.cancel()
        persistTask = nil
        guard let document = pendingDocument else { return }
        do {
            try saveQueue.sync { try profileStore.save(document) }
            pendingDocument = nil
        } catch {
            logStore.append(raw: "保存配置失败：\(error.localizedDescription)", level: .error)
        }
    }

    // MARK: - 选择与草稿

    private func stashCurrentDraftIfDirty() {
        guard !editorIsNewDraft, let draft = editorDraft, let baseline = editorDraftBaseline else { return }
        if draft != baseline {
            pendingDrafts[draft.id] = draft
        } else {
            pendingDrafts.removeValue(forKey: draft.id)
        }
    }

    func selectProfile(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        if currentProfileId != id || editorIsNewDraft {
            stashCurrentDraftIfDirty()
        }
        // 切换选择即离开「新建草稿」编辑态，编辑器跟随展示被选服务器（各自未保存草稿独立保留）
        editorIsNewDraft = false
        currentProfileId = id
        let saved = profile(id: id)
        editorDraft = pendingDrafts[id] ?? saved
        editorDraftBaseline = saved
        persist()
        logStore.append(raw: "切换当前服务器：\(profiles.first { $0.id == id }?.name ?? "?")", level: .info, profileId: id)
    }

    /// 设置默认服务器（nil = 恢复「上次使用的服务器」）。立即持久化；不改变当前选择，
    /// 默认只在下次启动装载时生效。
    func setDefaultProfile(_ id: UUID?) {
        if let id, !profiles.contains(where: { $0.id == id }) { return }
        defaultProfileId = id
        persist()
        if let id {
            logStore.append(raw: "已设为默认服务器：\(profiles.first { $0.id == id }?.name ?? "?")", level: .info, profileId: id)
        } else {
            logStore.append(raw: "默认服务器已恢复为「上次使用的服务器」", level: .info)
        }
    }

    /// 新 profile 的编辑初值。不含真实服务器默认值（约束：示例不得内置为默认）。
    func makeNewProfileDraft() -> ServerProfile {
        ServerProfile(
            name: "新服务器 \(profiles.count + 1)",
            host: "",
            sshPort: 22,
            username: "",
            remotePort: 17891
        )
    }

    func requestCreateProfile() {
        // 已在新建草稿态：不重置正在编辑的草稿（重复点击「添加服务器」不得清空已输入内容）
        guard !editorIsNewDraft || editorDraft == nil else { return }
        stashCurrentDraftIfDirty()
        editorIsNewDraft = true
        editorDraft = makeNewProfileDraft()
        editorDraftBaseline = editorDraft
    }

    /// 编辑器装载当前应显示的草稿：新建态沿用已有模板（兜底创建），否则取当前服务器（优先恢复未保存草稿）。
    func reloadEditorDraftFromCurrent() {
        if editorIsNewDraft {
            editorDraft = editorDraft ?? makeNewProfileDraft()
            editorDraftBaseline = editorDraft
        } else {
            let saved = current
            editorDraft = saved.flatMap { pendingDrafts[$0.id] } ?? saved
            editorDraftBaseline = saved
        }
    }

    /// 编辑器保存草稿。校验失败的非法配置拒绝保存（U06「拒绝保存」半边）。
    @discardableResult
    func saveDraftProfile(_ profile: ServerProfile) -> Bool {
        let validation = ServerProfileRule.validate(profile)
        guard validation.isValid else {
            logStore.append(
                raw: "服务器「\(profile.name)」配置未通过校验，已拒绝保存：\(validation.errors.joined(separator: "；"))",
                level: .error, profileId: profile.id
            )
            return false
        }
        pendingDrafts.removeValue(forKey: profile.id)
        editorIsNewDraft = false
        upsert(profile)
        currentProfileId = profile.id
        editorDraft = profile
        editorDraftBaseline = profile
        persist()
        if let conflict = remotePortConflictDescription(for: profile) {
            logStore.append(raw: "端口冲突提示：\(conflict)", level: .warning, profileId: profile.id)
        }
        return true
    }

    /// 还原当前已有服务器的未保存修改，回到磁盘已保存配置。
    func revertDraft() {
        guard !editorIsNewDraft else { return }
        if let id = currentProfileId {
            pendingDrafts.removeValue(forKey: id)
        }
        let saved = current
        editorDraft = saved
        editorDraftBaseline = saved
    }

    /// 放弃草稿。
    func discardDraft() {
        if !editorIsNewDraft, let id = currentProfileId {
            pendingDrafts.removeValue(forKey: id)
        }
        editorIsNewDraft = false
        editorDraft = nil
        editorDraftBaseline = nil
    }

    /// 指定服务器是否存在尚未保存的草稿变更（供侧栏提示用）。
    func hasPendingDraft(for id: UUID) -> Bool {
        if !editorIsNewDraft, let draft = editorDraft, draft.id == id, let baseline = editorDraftBaseline {
            return draft != baseline
        }
        if let stashed = pendingDrafts[id], let saved = profile(id: id) {
            return stashed != saved
        }
        return false
    }

    // MARK: - CRUD

    /// F02「端口冲突提示」：同主机同远程监听端口会互相顶掉远端监听。
    func remotePortConflictDescription(for profile: ServerProfile) -> String? {
        func ports(_ profile: ServerProfile) -> Set<Int> {
            switch profile.connectionMode {
            case .automatic:
                var result: Set<Int> = [profile.remotePort, profile.remoteSocksPort]
                if profile.httpAdapterEnabled { result.insert(profile.remoteHTTPPort) }
                return result
            case .staticForward:
                var result: Set<Int> = [profile.remotePort]
                if profile.httpAdapterEnabled { result.insert(profile.remoteHTTPPort) }
                return result
            case .reverseDynamic:
                var result: Set<Int> = [profile.remoteSocksPort]
                if profile.httpAdapterEnabled { result.insert(profile.remoteHTTPPort) }
                return result
            }
        }
        let requestedPorts = ports(profile)
        let conflicts = profiles.filter {
            $0.id != profile.id && $0.host == profile.host && !ports($0).isDisjoint(with: requestedPorts)
        }
        guard !conflicts.isEmpty else { return nil }
        let overlappingPorts = Set(conflicts.flatMap { ports($0).intersection(requestedPorts) })
        let portsText = overlappingPorts.sorted().map(String.init).joined(separator: "、")
        return "「\(profile.name)」与 \(conflicts.map(\.name).joined(separator: "、")) 在同一 SSH 主机上占用重叠的远程端口（\(portsText)），同时连接会互相失败"
    }

    /// 新增或更新。若目标 profile 存在活跃连接，则按规范提示需要重连。
    /// - Parameter deferPersist: 置 true 时暂缓落盘（批量导入用）：UI/状态通知（onProfileAdded、
    ///   重连偏好等）仍逐条触发，仅跳过本次 persist，由调用方在循环结束后统一落盘一次，
    ///   避免导入 N 条就全量原子写 N 次 profiles.json。调用方必须保证最终恰好补一次 persist。
    func upsert(_ profile: ServerProfile, deferPersist: Bool = false) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            let old = profiles[idx]
            profiles[idx] = profile
            let connectionRelevantChange = old.host != profile.host
                || old.sshPort != profile.sshPort
                || old.username != profile.username
                || old.authMode != profile.authMode
                || old.identityFilePath != profile.identityFilePath
                || old.remotePort != profile.remotePort
                || old.remoteSocksPort != profile.remoteSocksPort
                || old.remoteHTTPPort != profile.remoteHTTPPort
                || old.connectionMode != profile.connectionMode
                || old.httpAdapterEnabled != profile.httpAdapterEnabled
                || old.relayPort != profile.relayPort
            if connectionRelevantChange,
               var snap = snapshot(profile.id), snap.phase == .connected || snap.phase == .degraded {
                snap.phase = .degraded
                snap.humanReadableDetail = "配置已修改，需断开后重连才能生效（当前隧道仍使用旧配置）"
                applySnapshot(snap)
                logStore.append(raw: "服务器「\(profile.name)」连接参数已修改，需要手动重连", level: .warning, profileId: profile.id)
            }
            logStore.append(raw: "已保存服务器「\(profile.name)」", level: .success, profileId: profile.id)
            if !editorIsNewDraft, editorDraft?.id == profile.id {
                if editorDraft == editorDraftBaseline {
                    editorDraft = profile
                    editorDraftBaseline = profile
                } else {
                    if old.rememberPassword != profile.rememberPassword {
                        editorDraft?.rememberPassword = profile.rememberPassword
                    }
                    if old.proxySelectionMode != profile.proxySelectionMode {
                        editorDraft?.proxySelectionMode = profile.proxySelectionMode
                    }
                    if old.manualEndpoint != profile.manualEndpoint {
                        editorDraft?.manualEndpoint = profile.manualEndpoint
                    }
                    editorDraftBaseline = profile
                }
            } else if pendingDrafts[profile.id] != nil {
                if old.rememberPassword != profile.rememberPassword {
                    pendingDrafts[profile.id]?.rememberPassword = profile.rememberPassword
                }
                if old.proxySelectionMode != profile.proxySelectionMode {
                    pendingDrafts[profile.id]?.proxySelectionMode = profile.proxySelectionMode
                }
                if old.manualEndpoint != profile.manualEndpoint {
                    pendingDrafts[profile.id]?.manualEndpoint = profile.manualEndpoint
                }
            }
        } else {
            profiles.append(profile)
            onProfileAdded(profile.id)
            if currentProfileId == nil { currentProfileId = profile.id }
            logStore.append(raw: "新增服务器「\(profile.name)」", level: .success, profileId: profile.id)
        }
        updateReconnectPreference(profile.id, profile.reconnectEnabled, profile.rememberPassword)
        updateAutoRepairPreference(profile.id, profile.autoRepairEnabled)
        if deferPersist { return }
        persist()
    }

    /// 删除前的安全检查：活跃连接先断开（由本 App 管理的进程）。
    func delete(_ id: UUID) {
        onProfileRemoving(id) // 宿主：断开隧道、清密码/通知/快照/冲突卡等会话侧状态
        pendingDrafts.removeValue(forKey: id)
        if editorDraft?.id == id {
            editorDraft = nil
            editorDraftBaseline = nil
        }
        let name = profiles.first { $0.id == id }?.name ?? "?"
        profiles.removeAll { $0.id == id }
        if currentProfileId == id {
            currentProfileId = profiles.first?.id
        }
        if defaultProfileId == id {
            defaultProfileId = nil
        }
        logStore.append(raw: "已删除服务器「\(name)」", level: .warning, profileId: id)
        persist()
    }

    // MARK: - ~/.ssh/config 导入

    /// 可导入的 ssh config 条目；文件不存在返回 nil。
    func availableSSHConfigEntries() -> [SSHConfigEntry]? {
        SSHConfigParser.loadDefaultConfig()
    }

    /// 导入选中的条目为服务器（校验失败或与既有配置重复的跳过）。返回成功导入数。
    @discardableResult
    func importSSHConfigEntries(_ entries: [SSHConfigEntry]) -> Int {
        var imported = 0
        for entry in entries {
            var profile = ServerProfile(
                name: entry.alias,
                host: entry.hostName ?? entry.alias,
                sshPort: entry.port ?? 22,
                username: entry.user ?? "",
                remotePort: 17891
            )
            if let identity = entry.identityFile {
                profile.authMode = .identityFile
                profile.identityFilePath = identity
            }
            guard ServerProfileRule.validate(profile).isValid else { continue }
            guard !profiles.contains(where: {
                $0.host == profile.host && $0.sshPort == profile.sshPort && $0.username == profile.username
            }) else { continue }
            upsert(profile, deferPersist: true)
            imported += 1
        }
        if imported > 0 {
            // 批量导入只在循环结束后落盘一次：每条 upsert 的通知/日志已逐条发出，
            // 这里合并的仅是磁盘写入（N 次全量原子写 → 1 次），语义与逐条导入一致
            persist()
            logStore.append(raw: "从 ~/.ssh/config 导入 \(imported) 台服务器（仅 HostName/Port/User/IdentityFile，不含其他指令）", level: .success)
        }
        return imported
    }
}
