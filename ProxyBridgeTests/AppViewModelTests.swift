import XCTest
@testable import ProxyBridge

/// 记录调用的隧道服务替身。
@MainActor
final class TunnelSpy: TunnelService {
    var onEvent: (@MainActor (TunnelEvent) -> Void)?
    private(set) var connectCalls: [TunnelConfiguration] = []
    private(set) var disconnectCalls: [UUID] = []
    private(set) var systemDisconnectCalls: [(profileID: UUID, reason: String)] = []
    private(set) var healthCheckCalls: [UUID] = []
    private(set) var retargetCalls: [(profileID: UUID, endpoint: LocalProxyEndpoint)] = []
    var activeIDs: Set<UUID> = []

    func connect(configuration: TunnelConfiguration) {
        connectCalls.append(configuration)
    }

    func disconnect(profileID: UUID) {
        disconnectCalls.append(profileID)
    }

    func disconnectForSystemReason(profileID: UUID, reason: String) {
        systemDisconnectCalls.append((profileID, reason))
        disconnect(profileID: profileID)
    }

    func runHealthCheck(profileID: UUID) {
        healthCheckCalls.append(profileID)
    }

    func retargetLocalEndpoint(profileID: UUID, endpoint: LocalProxyEndpoint) {
        retargetCalls.append((profileID, endpoint))
    }

    func isActive(profileID: UUID) -> Bool {
        activeIDs.contains(profileID)
    }

    func terminateAllSessions() {
        disconnectCalls.append(contentsOf: activeIDs)
        activeIDs.removeAll()
    }

    func submitPassword(profileID: UUID, password: String, remember: Bool) {}
    private(set) var rememberedPassword: String?
    var secrets: PasswordStoring { InMemoryPasswordStore() }
    func cancelPasswordPrompt(profileID: UUID) {
        disconnectCalls.append(profileID)
    }

    /// 测试注入：模拟服务上报快照。
    func emit(_ snapshot: TunnelSnapshot) {
        onEvent?(.snapshot(snapshot))
    }
}

/// ViewModel 行为：持久化联动、校验拦截、事件应用、手动端点优先。
@MainActor
final class AppViewModelTests: XCTestCase {

    @discardableResult
    private func makeModel(directory: URL) -> (model: AppViewModel, tunnel: TunnelSpy, detector: MockProxyDetector) {
        let spy = TunnelSpy()
        let detector = MockProxyDetector()
        detector.simulatedLatency = 0.02
        let model = AppViewModel(
            profileStore: ProfileRepository(directoryURL: directory),
            settingsStore: AppSettingsStore(directoryURL: directory),
            tunnel: spy,
            proxyDetector: detector,
            logStore: LogStore(),
            secrets: InMemoryPasswordStore()
        )
        return (model, spy, detector)
    }

    /// 每个测试自建临时目录并在结束时清理（XCTest 的 setUp/tearDown 重写与 @MainActor 隔离不兼容）。
    private func withTempDir() -> TempDirectory {
        TempDirectory.make()
    }

    private func validProfile(name: String = "测试机") -> ServerProfile {
        ServerProfile(name: name, host: "10.11.154.192", sshPort: 20064, username: "sunyun", remotePort: 17891)
    }

    // MARK: 启动装配

    /// C2（1.10.0）：编辑器草稿随 AppViewModel（ProfileManager）存活——模拟设置窗
    /// 关闭重开（视图销毁重建），未保存修改不丢；保存后基线对齐；放弃即清空。
    func testEditorDraftSurvivesWindowReopen() throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        pinChineseForTesting()

        // 新建草稿并逐键写入（模拟用户输入到一半关掉设置窗）
        model.requestCreateProfile()
        XCTAssertTrue(model.editorIsNewDraft)
        var draft = try XCTUnwrap(model.editorDraft)
        draft.host = "10.9.9.9"
        model.editorDraft = draft
        XCTAssertNotEqual(model.editorDraft, model.editorDraftBaseline, "逐键写入后应与基线不一致（未保存保护条件成立）")

        // 窗口重开：视图重建（@State 全新），task 里未保存保护依赖的模型状态原样还在
        XCTAssertEqual(model.editorDraft?.host, "10.9.9.9", "重开窗口不得重置未保存草稿")
        XCTAssertEqual(model.editorDraft?.name, draft.name)

        // 保存 → 草稿与基线对齐、退出新建态；再次「添加服务器」得全新模板
        draft.username = "u"
        XCTAssertTrue(model.saveDraftProfile(draft))
        XCTAssertEqual(model.editorDraft, model.editorDraftBaseline)
        XCTAssertFalse(model.editorIsNewDraft)
        model.requestCreateProfile()
        XCTAssertNotEqual(model.editorDraft?.id, draft.id, "保存后的新建草稿应是新模板")

        // 放弃草稿 → 全清
        model.discardDraft()
        XCTAssertNil(model.editorDraft)
        XCTAssertNil(model.editorDraftBaseline)
        XCTAssertFalse(model.editorIsNewDraft)
    }

    func testBootstrapEmptyStartsDetection() async {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        pinChineseForTesting() // model 初始化会把语言切到跟随系统（CI=en）
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertTrue(model.overallPresentation.title == "未配置")
        let gotCandidates = await waitUntilMain { !model.detection.candidates.isEmpty }
        XCTAssertTrue(gotCandidates, "Mock 检测器应产出候选（测试替身）")
        XCTAssertFalse(model.detection.limitations.isEmpty, "测试替身必须注明非实测")
    }

    func testBootstrapLoadsPersistedProfiles() async {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let p = validProfile()
        let doc = ProfilesDocument(schemaVersion: 1, profiles: [p], currentProfileId: p.id)
        try? ProfileRepository(directoryURL: temp.url).save(doc)

        let (model, _, _) = makeModel(directory: temp.url)
        let loaded = await waitUntilMain { model.currentProfileId == p.id }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertEqual(model.currentProfileId, p.id)
        XCTAssertEqual(model.currentSnapshot.phase, .idle)
    }

    // MARK: 健康摘要装配（菜单栏折叠行，概览页将共用）

    func testHealthSummaryStaticRowsAndHonestUnverified() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        // pin 必须在 makeModel 之后：AppViewModel 初始化会把语言切回跟随系统（CI=en）
        pinChineseForTesting()
        let p = validProfile()
        model.saveDraftProfile(p)

        // idle：SSH 层失败 → 摘要红、置位展开、点名失败行
        XCTAssertEqual(model.displaysDynamicMode, false, "automatic 配置在快照未生效前按静态展示")
        XCTAssertEqual(model.healthCheckRows.map(\.title), ["本地代理", "SSH 隧道", "远端代理"])
        XCTAssertEqual(model.healthSummary.title, "1 项检查未通过")
        XCTAssertEqual(model.healthSummary.failedTitles, ["SSH 隧道"])
        XCTAssertTrue(model.healthSummary.shouldExpandDetails)

        // connected + 远端未验证 → 2/3 已验证：unknown 绝不并入「通过」
        spy.emit(TunnelSnapshot(
            profileId: p.id, phase: .connected,
            localProxyVerified: true, sshProcessRunning: true, remoteProbeVerified: nil,
            lastRemoteProbeAt: nil, humanReadableDetail: "t"
        ))
        XCTAssertEqual(model.healthSummary.title, "2/3 项已验证")
        XCTAssertEqual(model.healthSummary.tone, .orange)
        XCTAssertFalse(model.healthSummary.shouldExpandDetails)
    }

    func testHealthSummaryDynamicModeRenamesRowsAndAddsHTTPAdapter() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        // pin 必须在 makeModel 之后：AppViewModel 初始化会把语言切回跟随系统（CI=en）
        pinChineseForTesting()
        var p = validProfile(name: "动态机")
        p.connectionMode = .reverseDynamic
        model.saveDraftProfile(p)

        XCTAssertTrue(model.displaysDynamicMode)
        XCTAssertEqual(
            model.healthCheckRows.map(\.title),
            ["Mac 网络出口", "SSH 隧道", "远端 SOCKS5", "HTTP 兼容入口"],
            "动态模式改用出口语义标题，且 HTTP 兼容入口默认计入"
        )

        // 动态模式本地层走 networkReachability（快照生效 reverseDynamic 后）；
        // HTTP 入口 notRequested → 未验证，摘要 3/4 不得全绿
        spy.emit(TunnelSnapshot(
            profileId: p.id, phase: .connected,
            localProxyVerified: nil, sshProcessRunning: true, remoteProbeVerified: true,
            lastRemoteProbeAt: Date(), humanReadableDetail: "t",
            effectiveMode: .reverseDynamic, networkReachability: true
        ))
        XCTAssertEqual(model.healthSummary.title, "3/4 项已验证", "HTTP 入口未验证（notRequested）时不得全绿")
        XCTAssertEqual(model.healthSummary.tone, .orange)
    }

    // MARK: 导航（概览为首页：先看状态，再进配置）

    func testSettingsOpenOnOverviewTabFirst() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        pinChineseForTesting() // 与其他测试一致：pin 在 makeModel 之后
        XCTAssertEqual(SettingsTab.allCases.first, .overview, "概览必须是第一个分区")
        XCTAssertEqual(model.settingsTab, .overview, "设置窗口默认落在概览页")
        model.openSettings(tab: .servers)
        XCTAssertEqual(model.settingsTab, .servers)
    }

    // MARK: 默认服务器（启动时选中）

    func testLaunchSelectsDefaultServerOverLastUsedAndDeleteClearsIt() async throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let a = validProfile(name: "A")
        var b = validProfile(name: "B")
        b.id = UUID()
        // 上次使用 B，默认 A → 启动装载应选中 A
        var doc = ProfilesDocument(schemaVersion: 1, profiles: [a, b], currentProfileId: b.id)
        doc.defaultProfileId = a.id
        try ProfileRepository(directoryURL: temp.url).save(doc)

        let (model, _, _) = makeModel(directory: temp.url)
        pinChineseForTesting()
        // 启动装载异步化：等待后台读盘完成并回主线程应用
        let loaded = await waitUntilMain { model.currentProfileId == a.id }
        XCTAssertTrue(loaded, "启动时应选中默认服务器而非上次使用")
        XCTAssertEqual(model.defaultServerProfileId, a.id)

        // 删除默认服务器 → 默认位清空并持久化，选择回退到剩余服务器
        model.deleteProfile(a.id)
        XCTAssertNil(model.defaultServerProfileId)
        XCTAssertEqual(model.currentProfileId, b.id)
        model.profileManager.flushPersist()
        XCTAssertNil(try ProfileRepository(directoryURL: temp.url).load().defaultProfileId)

        // 重新指定与恢复「上次使用」
        model.setDefaultServerProfile(b.id)
        XCTAssertEqual(model.defaultServerProfileId, b.id)
        model.setDefaultServerProfile(nil)
        XCTAssertNil(model.defaultServerProfileId)
        model.profileManager.flushPersist()
        XCTAssertNil(try ProfileRepository(directoryURL: temp.url).load().defaultProfileId)
        XCTAssertEqual(model.currentProfileId, b.id, "设置默认不改变当前选择，只影响下次启动")
    }

    // MARK: 保存 / 删除

    func testSaveDraftProfilePersistsAndSelects() throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        let p = validProfile(name: "新机器")
        model.saveDraftProfile(p)
        XCTAssertEqual(model.profiles.last?.id, p.id)
        XCTAssertEqual(model.currentProfileId, p.id)

        // 独立仓库重读：确认真实落盘
        model.profileManager.flushPersist()
        let reloaded = try ProfileRepository(directoryURL: temp.url).load()
        XCTAssertEqual(reloaded.profiles.first?.name, "新机器")
    }

    func testDeleteProfileStopsTunnelAndFallsBack() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        let a = validProfile(name: "A")
        let b = ServerProfile(name: "B", host: "b.example.com", sshPort: 22, username: "u2", remotePort: 7891)
        model.saveDraftProfile(a)
        model.saveDraftProfile(b)
        model.selectProfile(b.id)
        spy.activeIDs = [b.id]

        model.deleteProfile(b.id)

        XCTAssertTrue(spy.disconnectCalls.contains(b.id), "删除活跃 profile 必须先断开")
        XCTAssertFalse(model.profiles.contains { $0.id == b.id })
        XCTAssertEqual(model.currentProfileId, a.id, "回退到剩余第一个")
    }

    // MARK: 连接前置校验

    func testInvalidProfileRejectedAtSaveAndConnect() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)

        // U06「拒绝保存」：非法配置不得落盘
        var bad = validProfile()
        bad.host = "bad host"
        let saved = model.saveDraftProfile(bad)
        XCTAssertFalse(saved, "非法配置必须拒绝保存")
        XCTAssertTrue(model.profiles.isEmpty, "非法配置不得进入列表")

        // U06「拒绝连接」：绕过 UI 注入非法配置时，连接前置校验拦截
        model.upsertProfile(bad)
        model.connect()
        XCTAssertTrue(spy.connectCalls.isEmpty, "校验失败不得发起连接")
        XCTAssertEqual(model.currentSnapshot.phase, .error)
        XCTAssertTrue(model.currentSnapshot.humanReadableDetail.contains("校验"))
    }

    func testRemotePortConflictDetected() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        let a = validProfile(name: "A")
        model.saveDraftProfile(a)
        let b = ServerProfile(name: "B", host: a.host, sshPort: a.sshPort, username: "u2", remotePort: a.remotePort)
        XCTAssertNotNil(model.remotePortConflictDescription(for: b), "同主机同远程端口必须提示冲突")

        let c = ServerProfile(name: "C", host: "other.example.com", sshPort: 22, username: "u3", remotePort: a.remotePort)
        XCTAssertNil(model.remotePortConflictDescription(for: c), "不同主机同端口不冲突")
    }

    func testConnectPassesResolvedEndpointToService() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, detector) = makeModel(directory: temp.url)
        model.saveDraftProfile(validProfile())
        // 经检测协议注入已验证候选（ViewModel 在装配时已注册回调）
        var state = ProxyDetectionState()
        state.candidates = [
            ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .systemHTTP),
                capability: .verified
            ),
        ]
        detector.onStateChange?(state)
        XCTAssertEqual(model.detection.candidates.count, 1)

        model.connect()
        XCTAssertEqual(spy.connectCalls.count, 1)
        XCTAssertEqual(spy.connectCalls.first?.localEndpoint?.port, 7897)
        XCTAssertEqual(spy.connectCalls.first?.profile.host, "10.11.154.192")
    }

    // MARK: 事件应用与「需重连」提示

    func testUpsertWhileConnectedFlagsReconnect() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        let p = validProfile()
        model.saveDraftProfile(p)
        spy.emit(TunnelSnapshot(
            profileId: p.id, phase: .connected, localProxyVerified: true,
            sshProcessRunning: true, remoteProbeVerified: true,
            lastRemoteProbeAt: Date(), humanReadableDetail: "端到端验证通过"
        ))
        XCTAssertEqual(model.currentSnapshot.phase, .connected)

        var edited = p
        edited.remotePort = 7891
        model.upsertProfile(edited)

        XCTAssertEqual(model.snapshots[p.id]?.phase, .degraded, "参数变更后不保留 connected")
        XCTAssertTrue(model.snapshots[p.id]?.humanReadableDetail.contains("重连") ?? false)
    }

    // MARK: 手动端点（U05 优先级）

    func testApplyManualEndpointValidatesAndPersists() throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        let p = validProfile()
        model.saveDraftProfile(p)

        let bad = model.applyManualEndpoint(host: "0.0.0.0", port: 7897, protocol: .http)
        XCTAssertFalse(bad.isEmpty, "非回环地址必须报错")

        let ok = model.applyManualEndpoint(host: "127.0.0.1", port: 1080, protocol: .socks5)
        XCTAssertTrue(ok.isEmpty)
        XCTAssertEqual(model.currentProfile?.proxySelectionMode, .manual)
        XCTAssertEqual(model.currentProfile?.manualEndpoint?.port, 1080)

        model.profileManager.flushPersist()
        let reloaded = try ProfileRepository(directoryURL: temp.url).load()
        XCTAssertEqual(reloaded.profiles.first?.proxySelectionMode, .manual, "手动模式真实落盘")
    }

    // MARK: 用户断开语义

    func testUserDisconnectRoutesToService() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        let p = validProfile()
        model.saveDraftProfile(p)
        model.connect()
        model.disconnect()
        XCTAssertEqual(spy.disconnectCalls, [p.id])
    }

    // MARK: 复制命令

    func testRemoteCommandTextReflectsVerification() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        model.saveDraftProfile(validProfile())
        let text = model.remoteCommandText()
        XCTAssertNotNil(text)
        XCTAssertTrue(text?.contains("尚未通过") ?? false, "未验证时复制命令须带提醒")
    }

    func testDynamicCommandCopyDoesNotLabelSOCKSPortAsHTTP() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        var profile = validProfile()
        profile.connectionMode = .reverseDynamic
        XCTAssertTrue(profile.httpAdapterEnabled, "Codex HTTP 兼容入口应默认开启")
        model.saveDraftProfile(profile)

        let bPlus = model.remoteCommandText()
        XCTAssertNotNil(model.remoteHTTPCompatibilityText())
        XCTAssertTrue(bPlus?.contains("HTTP_PROXY=http://127.0.0.1:7890") == true)
        XCTAssertTrue(bPlus?.contains("--socks5-hostname 127.0.0.1:17890") == true)
        XCTAssertFalse(bPlus?.contains("HTTP_PROXY=http://127.0.0.1:17890") == true)

        profile.httpAdapterEnabled = false
        model.upsertProfile(profile)
        let socksOnly = model.remoteCommandText()
        XCTAssertNil(model.remoteHTTPCompatibilityText(), "明确关闭适配器时不应生成 HTTP_PROXY 命令")
        XCTAssertTrue(socksOnly?.contains("--socks5-hostname 127.0.0.1:17890") == true)
        XCTAssertFalse(socksOnly?.contains("HTTP_PROXY=http://127.0.0.1:17890") == true)
    }

    // MARK: 本地代理动态感知（U15：端点变化 → 无缝切换 / 本地失败 → 主动重扫）

    /// 可脚本化检测器：测试直接推送检测状态（模拟 SCDynamicStore 变化后的重扫完成）。
    @MainActor
    final class ScriptedDetector: ProxyDetectorService {
        var onStateChange: (@MainActor (ProxyDetectionState) -> Void)?
        private(set) var detectCalls = 0
        func startObservingSystemChanges() -> Bool { true }
        func detect() { detectCalls += 1 }
        func push(_ state: ProxyDetectionState) { onStateChange?(state) }
    }

    private func verifiedState(port: Int, protocol proto: ProxyProtocol = .http) -> ProxyDetectionState {
        var state = ProxyDetectionState()
        state.candidates = [
            ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "127.0.0.1", port: port, protocol: `proto`, origin: .systemHTTP, verifiedAt: Date()),
                capability: .verified,
                note: "测试注入"
            )
        ]
        return state
    }

    /// 活跃静态转发的快照（effectiveMode = staticForward + 活跃端点）。
    private func activeStaticSnapshot(profile: ServerProfile, endpoint: LocalProxyEndpoint?) -> TunnelSnapshot {
        var snap = TunnelSnapshot.idle(profile.id)
        snap.phase = .connected
        snap.localProxyVerified = true
        snap.sshProcessRunning = true
        snap.remoteProbeVerified = true
        snap.effectiveMode = .staticForward
        snap.activeLocalEndpoint = endpoint
        snap.humanReadableDetail = "远端代理已验证（HTTP 200）"
        return snap
    }

    @discardableResult
    private func makeModelWithScriptedDetector(directory: URL) -> (model: AppViewModel, tunnel: TunnelSpy, detector: ScriptedDetector) {
        let spy = TunnelSpy()
        let detector = ScriptedDetector()
        let model = AppViewModel(
            profileStore: ProfileRepository(directoryURL: directory),
            settingsStore: AppSettingsStore(directoryURL: directory),
            tunnel: spy,
            proxyDetector: detector,
            logStore: LogStore(),
            secrets: InMemoryPasswordStore()
        )
        return (model, spy, detector)
    }

    func testProxyEndpointChangeRetargetsActiveStaticTunnel() async {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, detector) = makeModelWithScriptedDetector(directory: temp.url)
        var profile = validProfile(name: "动态跟随")
        profile.connectionMode = .staticForward
        model.saveDraftProfile(profile)
        profile = model.profiles[0]

        // 建立活跃静态隧道：使用 7897 端点
        let old = LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .systemHTTP)
        spy.activeIDs.insert(profile.id)
        spy.emit(activeStaticSnapshot(profile: profile, endpoint: old))

        // 系统代理变化 → 重扫完成，新端点 7898（协议也变化）
        detector.push(verifiedState(port: 7898, protocol: .socks5))
        let called = await waitUntilMain { spy.retargetCalls.count == 1 }
        XCTAssertTrue(called, "端点变化应触发无缝切换")
        XCTAssertEqual(spy.retargetCalls.first?.endpoint.port, 7898)
        XCTAssertEqual(spy.retargetCalls.first?.endpoint.protocol, .socks5)
        XCTAssertEqual(spy.retargetCalls.first?.profileID, profile.id)

        // 相同端点的重复扫描（verifiedAt 变化但 id 不变）不得再次触发
        detector.push(verifiedState(port: 7898, protocol: .socks5))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(spy.retargetCalls.count, 1, "端点未变化时不得重复下发切换")
    }

    func testProxyEndpointChangeSkipsDynamicAndInactiveTunnels() async {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, detector) = makeModelWithScriptedDetector(directory: temp.url)

        // 动态 SOCKS5 会话：不需要本地端点，不切换
        var dynamic = validProfile(name: "动态机")
        dynamic.connectionMode = .reverseDynamic
        model.saveDraftProfile(dynamic)
        dynamic = model.profiles[0]
        var dynSnap = TunnelSnapshot.idle(dynamic.id)
        dynSnap.phase = .connected
        dynSnap.sshProcessRunning = true
        dynSnap.remoteProbeVerified = true
        dynSnap.effectiveMode = .reverseDynamic
        spy.activeIDs.insert(dynamic.id)
        spy.emit(dynSnap)

        // 未连接的静态 profile：不切换
        let idle = validProfile(name: "闲置机")
        model.saveDraftProfile(idle)

        detector.push(verifiedState(port: 7898))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(spy.retargetCalls.isEmpty, "动态模式与未连接会话都不应触发切换")
    }

    func testLocalFailureTriggersDetectorRescan() async {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, detector) = makeModelWithScriptedDetector(directory: temp.url)
        let profile = validProfile(name: "自愈机")
        model.saveDraftProfile(profile)
        let current = model.profiles[0]
        spy.activeIDs.insert(current.id)
        spy.emit(activeStaticSnapshot(profile: current, endpoint: nil))

        // 本地验证失败（degraded + localProxyVerified=false + SSH 存活）→ 主动重扫
        // （bootstrap 已调用过一次 detect，此处以差值断言）
        let detectCallsBefore = detector.detectCalls
        var failed = activeStaticSnapshot(profile: current, endpoint: nil)
        failed.phase = .degraded
        failed.localProxyVerified = false
        failed.humanReadableDetail = "本地健康检查完成：代理未通过验证"
        spy.emit(failed)
        XCTAssertEqual(detector.detectCalls, detectCallsBefore + 1, "本地失败应触发一次主动重扫")

        // 冷却窗口内的重复失败快照不重复触发
        spy.emit(failed)
        XCTAssertEqual(detector.detectCalls, detectCallsBefore + 1, "冷却窗口内不得重复重扫")
    }

    // MARK: 多台活跃会话聚合（1.11.0 A-3）

    /// 多台活跃时：图标取聚合最差 tone，「其他在连」排除当前选中并点名需注意项。
    func testActiveSessionDigestAggregatesWorstToneAcrossProfiles() throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        pinChineseForTesting()

        let a = validProfile(name: "服务器A")
        let b = validProfile(name: "服务器B")
        model.upsertProfile(a)
        model.upsertProfile(b)
        model.selectProfile(a.id)

        // 单台活跃：digest 不聚合（worstTone nil），图标维持单台行为
        spy.activeIDs.insert(a.id)
        var snap = activeStaticSnapshot(profile: a, endpoint: nil)
        spy.emit(snap)
        XCTAssertNil(model.activeSessionDigest.worstTone, "单台活跃不得改变既有单台呈现")
        XCTAssertTrue(model.activeSessionDigest.others.isEmpty)

        // 两台活跃：A 已连接（绿）、B 降级（橙）→ 最差 tone 橙，others 只含 B
        spy.activeIDs.insert(b.id)
        snap = activeStaticSnapshot(profile: a, endpoint: nil)
        spy.emit(snap)
        var bSnap = TunnelSnapshot.idle(b.id)
        bSnap.phase = .degraded
        bSnap.localProxyVerified = false
        bSnap.sshProcessRunning = true
        bSnap.humanReadableDetail = "本地代理未通过验证"
        spy.emit(bSnap)

        let digest = model.activeSessionDigest
        XCTAssertEqual(digest.activeCount, 2)
        XCTAssertEqual(digest.worstTone, .orange, "未选中服务器的降级必须反映到聚合")
        XCTAssertEqual(digest.worstItem?.name, "服务器B")
        XCTAssertEqual(digest.others.map(\.name), ["服务器B"], "当前选中的服务器不在 others 里")
        XCTAssertTrue(model.menuBarSymbolName.contains("exclamationmark"), "多台含降级时图标应为警示形态")

        // 切到 B 后 others 只剩 A；图标 tone 不变（仍是那台降级的 B，现在是当前台）
        model.selectProfile(b.id)
        let switched = model.activeSessionDigest
        XCTAssertEqual(switched.others.map(\.name), ["服务器A"])
        XCTAssertEqual(switched.worstTone, .orange)

        // 全部健康：worstTone 绿、others 里无点名项
        let healthyB = activeStaticSnapshot(profile: b, endpoint: nil)
        spy.emit(healthyB)
        XCTAssertEqual(model.activeSessionDigest.worstTone, .green)
    }

    /// 注意度序：red > orange > blue > green > gray（防御性最低）。
    func testToneAttentionRankOrder() {
        XCTAssertGreaterThan(AppViewModel.toneAttentionRank(.red), AppViewModel.toneAttentionRank(.orange))
        XCTAssertGreaterThan(AppViewModel.toneAttentionRank(.orange), AppViewModel.toneAttentionRank(.blue))
        XCTAssertGreaterThan(AppViewModel.toneAttentionRank(.blue), AppViewModel.toneAttentionRank(.green))
        XCTAssertGreaterThan(AppViewModel.toneAttentionRank(.green), AppViewModel.toneAttentionRank(.gray))
    }

    /// 多台活跃时无障碍标题聚合描述；单台保持既有单台标题。
    func testMenuBarAccessibilityTitleAggregation() throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, spy, _) = makeModel(directory: temp.url)
        pinChineseForTesting()

        let a = validProfile(name: "服务器A")
        let b = validProfile(name: "服务器B")
        model.upsertProfile(a)
        model.upsertProfile(b)
        model.selectProfile(a.id)
        XCTAssertEqual(model.menuBarAccessibilityTitle, model.overallPresentation.title, "零台活跃时保持单台标题")

        spy.activeIDs.formUnion([a.id, b.id])
        spy.emit(activeStaticSnapshot(profile: a, endpoint: nil))
        var bSnap = TunnelSnapshot.idle(b.id)
        bSnap.phase = .error
        bSnap.sshProcessRunning = true
        bSnap.humanReadableDetail = "连接失败"
        spy.emit(bSnap)
        XCTAssertTrue(model.menuBarAccessibilityTitle.contains("2 台活跃"), model.menuBarAccessibilityTitle)
        XCTAssertTrue(model.menuBarAccessibilityTitle.contains("服务器B"), "最需注意的服务器要点名")
    }

    /// P0 草稿状态机：切换服务器时不卡在上一台草稿，原草稿独立保留并可还原。
    func testEditorDraftSwitchesCleanlyBetweenServersAndReverts() throws {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        pinChineseForTesting()

        let a = validProfile(name: "A")
        let b = ServerProfile(name: "B", host: "10.0.0.2", sshPort: 22, username: "u2", remotePort: 17892)
        model.saveDraftProfile(a)
        model.saveDraftProfile(b)
        model.selectProfile(a.id)
        model.reloadEditorDraftFromCurrent()

        var draftA = try XCTUnwrap(model.editorDraft)
        draftA.host = "10.8.8.8"
        model.editorDraft = draftA
        XCTAssertTrue(model.hasPendingDraft(for: a.id))
        XCTAssertFalse(model.hasPendingDraft(for: b.id))

        model.selectProfile(b.id)
        XCTAssertEqual(model.editorDraft?.id, b.id, "切到 B 后编辑器必须展示 B，不得卡在 A")
        XCTAssertEqual(model.editorDraft?.host, b.host)
        XCTAssertTrue(model.hasPendingDraft(for: a.id), "A 的未保存修改应独立保留")

        model.selectProfile(a.id)
        XCTAssertEqual(model.editorDraft?.host, "10.8.8.8", "切回 A 应恢复之前的未保存草稿")
        XCTAssertNotEqual(model.editorDraft, model.editorDraftBaseline)

        model.revertDraft()
        XCTAssertEqual(model.editorDraft?.host, a.host)
        XCTAssertEqual(model.editorDraft, model.editorDraftBaseline)
        XCTAssertFalse(model.hasPendingDraft(for: a.id))
    }

    /// P1 复制反馈：复制命令/日志时更新瞬时状态标识。
    func testCopyActionsTriggerTransientFeedback() {
        let temp = withTempDir()
        defer { temp.removeAll() }
        let (model, _, _) = makeModel(directory: temp.url)
        pinChineseForTesting()

        var copied: [String] = []
        model.writeToPasteboard = { copied.append($0) }
        model.saveDraftProfile(validProfile(name: "A"))
        XCTAssertNil(model.copyFeedbackMessage)
        model.copyRemoteCommandToPasteboard()
        XCTAssertEqual(model.copyFeedbackMessage, "已复制")
        XCTAssertEqual(copied.count, 1)
    }

    /// P0 L10n 补齐抽检：英文模式下新增文案与漏翻键完整映射。
    func testNewUIKeysTranslateInEnglish() {
        L10n.apply(.english)
        defer { L10n.apply(.chinese) }
        let expected: [String: String] = [
            "跟随系统": "System",
            "已保存": "Saved",
            "还原修改": "Revert changes",
            "已复制": "Copied",
            "未保存": "Unsaved",
            "出于安全考虑，仅支持本机回环地址": "Loopback addresses only for security",
            "内容与日志同规则脱敏；可在附加到 issue 前打开检查。": "Redacted with the same rules as logs; you can review it before attaching to an issue.",
            "动态 SOCKS5": "Dynamic SOCKS5",
            "当前首选": "Active choice",
            "连接与自愈": "Connection & self-healing",
            "已清空视图（磁盘日志保留）": "View cleared (disk log kept)",
            "已应用": "Applied",
            "连接后监听在 Linux 本机 · 仅 127.0.0.1": "Will listen on Linux host · 127.0.0.1 only",
        ]
        for (zh, en) in expected {
            XCTAssertEqual(L10n.t(zh), en)
        }
    }
}
