import Foundation

extension SmokeMain {
    @MainActor
    static func runtimeChecks() async {
        let profile = ServerProfile(name: "runtime", host: "test.invalid", sshPort: 22, username: "test", remotePort: 17891)
        check("N07", "Codex HTTP compatibility defaults to port 7890 while SOCKS5 stays distinct",
              profile.httpAdapterEnabled && profile.remoteHTTPPort == 7_890
              && profile.remoteSocksPort == 17_890)
        let endpoint = LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .systemHTTP)
        let config = TunnelConfiguration(profile: profile, localEndpoint: endpoint)
        // HTTP 兼容入口已改为 App 内实现（远端零依赖）：转发串必须远端/本地均绑定回环
        check("P01", "HTTP 入口转发只绑定回环（远端 7890 → Mac 本地入口）",
              SSHCommandBuilder.httpEntryForwardArgument(profile: profile, localPort: 45_001)
                  == "127.0.0.1:7890:127.0.0.1:45001")
        check("P02", "动态模式附加 HTTP 入口转发后共两条 -R 且均不含通配绑定",
              { let args = SSHCommandBuilder.arguments(profile: profile, mode: .reverseDynamic, httpEntryLocalPort: 45_001)
                let forwards = args.indices.filter { args[$0] == "-R" }.map { args[$0 + 1] }
                return forwards.count == 2 && forwards.allSatisfy { $0.hasPrefix("127.0.0.1:") } }())
        func shellParses(_ script: String) -> Bool {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ProxyBridge-(UUID()).sh")
            defer { try? FileManager.default.removeItem(at: url) }
            do { try Data(script.utf8).write(to: url) } catch { return false }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", url.path]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        check("P03", "HTTP 入口与远端探测脚本通过本机 POSIX shell 语法检查",
              shellParses(RemoteProbeCommand.script(remotePort: 7890, protocol: .http,
                                                    urlString: CurlProxyProbe.verificationURL)))
        func snapshot(_ phase: TunnelPhase, detail: String = "", kind: TunnelFailureKind? = nil) -> TunnelSnapshot {
            var value = TunnelSnapshot.idle(profile.id)
            value.phase = phase; value.humanReadableDetail = detail; value.failureKind = kind
            value.sshProcessRunning = phase == .connected || phase == .degraded
            value.localProxyVerified = value.sshProcessRunning ? true : nil
            value.remoteProbeVerified = value.sshProcessRunning ? true : nil
            return value
        }
        func make() -> (ManagedTunnelService, RuntimeTunnelSpy) {
            let spy = RuntimeTunnelSpy()
            let runtime = ManagedTunnelService(underlying: spy)
            runtime.retryBaseSeconds = 0.03
            runtime.maximumRetrySeconds = 0.1
            runtime.monitorTickSeconds = 0.01
            runtime.localIntervalOverride = 0.03
            runtime.remoteIntervalOverride = 0.08
            runtime.wakeDelaySeconds = 0.03
            return (runtime, spy)
        }
        check("D01", "指数退避有上限", ManagedTunnelService.retryDelay(attempt: 0) == 1
              && ManagedTunnelService.retryDelay(attempt: 3) == 8 && ManagedTunnelService.retryDelay(attempt: 100) == 60)
        // 抖动：注入固定 ±20% 验证公式；随机抖动落在 [0.8x, 1.2x] 区间
        let jitterRuntime = make().0
        jitterRuntime.retryBaseSeconds = 1
        jitterRuntime.maximumRetrySeconds = 60
        jitterRuntime.retryJitterOverride = 0.2
        check("D01b", "退避抖动按注入比例放大", jitterRuntime.jitteredRetryDelay(attempt: 3) == 9.6)
        jitterRuntime.retryJitterOverride = -0.2
        check("D01c", "退避抖动按注入比例缩小", jitterRuntime.jitteredRetryDelay(attempt: 3) == 6.4)
        jitterRuntime.retryJitterOverride = nil
        let randomDelays = (0..<20).map { _ in jitterRuntime.jitteredRetryDelay(attempt: 3) }
        check("D01d", "随机抖动落在 ±20% 区间", randomDelays.allSatisfy { $0 >= 6.4 && $0 <= 9.6 })
        check("D02", "认证与转发配置错误不自动重试",
              !ManagedTunnelService.shouldRetry(snapshot(.authRequired))
              && !ManagedTunnelService.shouldRetry(snapshot(.error, detail: "远程监听端口建立失败", kind: .remoteBindConflict)))
        let (runtime, spy) = make()
        runtime.connect(configuration: config)
        runtime.connect(configuration: config)
        check("D03", "运行时仍防止双连击", spy.connections.count == 1)
        spy.emit(snapshot(.error, detail: "网络不可达", kind: .transientNetwork))
        let retried = await waitSmokeUntil { spy.connections.count == 2 }
        check("D04", "网络断线自动建立新连接", retried)
        spy.emit(snapshot(.error, detail: "网络不可达", kind: .transientNetwork))
        runtime.disconnect(profileID: profile.id)
        let stoppedCount = spy.connections.count
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("D05", "用户断开取消退避并保持终态", spy.connections.count == stoppedCount && !runtime.isActive(profileID: profile.id))
        runtime.terminateAllSessions()

        let (auth, authSpy) = make()
        auth.connect(configuration: config)
        authSpy.emit(snapshot(.authRequired, detail: "服务器主机密钥未通过校验"))
        auth.prepareForSleep(); auth.resumeAfterWake()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D06", "认证终态在唤醒后也不重试", authSpy.connections.count == 1)
        auth.terminateAllSessions()

        let (periodic, periodicSpy) = make()
        periodic.connect(configuration: config)
        periodicSpy.emit(snapshot(.connected))
        let checked = await waitSmokeUntil { periodicSpy.localChecks > 0 && periodicSpy.remoteChecks > 0 }
        check("D07", "本地与远端检查按各自周期调度", checked)
        periodic.disconnect(profileID: profile.id)
        let checkCount = periodicSpy.localChecks + periodicSpy.remoteChecks
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D08", "断开后停止周期探测", periodicSpy.localChecks + periodicSpy.remoteChecks == checkCount)
        periodic.terminateAllSessions()

        let (wake, wakeSpy) = make()
        wake.connect(configuration: config); wakeSpy.emit(snapshot(.connected))
        wake.prepareForSleep(); wake.resumeAfterWake()
        let woke = await waitSmokeUntil { wakeSpy.connections.count == 2 }
        check("D09", "睡眠清理进程，唤醒恢复允许的连接", woke && wakeSpy.stops == 1)
        wakeSpy.emit(snapshot(.connected)); wake.prepareForSleep()
        wake.disconnect(profileID: profile.id); wake.resumeAfterWake()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D10", "休眠期间手动断开不在唤醒后恢复", wakeSpy.connections.count == 2)
        wake.terminateAllSessions()

        let (disabled, disabledSpy) = make()
        disabled.connect(configuration: config)
        disabledSpy.emit(snapshot(.error, detail: "网络不可达", kind: .transientNetwork))
        disabled.updateReconnectPreference(profileID: profile.id, enabled: false, rememberPassword: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D11", "关闭自动重连立即取消待重试任务", disabledSpy.connections.count == 1 && !disabled.isActive(profileID: profile.id))
        disabled.terminateAllSessions()

        let (off, offSpy) = make()
        var noRecovery = config; noRecovery.profile.reconnectEnabled = false
        off.connect(configuration: noRecovery); offSpy.emit(snapshot(.connected))
        off.prepareForSleep(); off.resumeAfterWake()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D24", "未启用恢复的连接不在唤醒后重建", offSpy.connections.count == 1)
        off.terminateAllSessions()

        // 回归：退避排程在休眠中被取消后，取消路径必须摘除条目；
        // 否则孤儿 Task 让 isActive 永真，唤醒后 scheduleRetry 被守卫拦死、
        // 手动 connect 也被静默拒绝（唤醒永不恢复）。
        // 关键时序：第二次失败后的退避任务必须「尚在睡眠中」就被休眠取消
        // （wakeDelay 0.03s < 退避 0.1s，中间只停 5ms）——旧代码下被取消
        // 的任务走 catch-return 泄漏孤儿条目，唤醒后无法恢复（connections 停在 2）；
        // 若等退避任务自行执行完再休眠，则测不到取消路径。
        let (backoffWake, backoffSpy) = make()
        backoffWake.connect(configuration: config)
        backoffSpy.emit(snapshot(.error, detail: "网络不可达", kind: .transientNetwork))
        let firstRetryDone = await waitSmokeUntil { backoffSpy.connections.count == 2 }
        check("D29a", "首次断线退避正常完成重连", firstRetryDone)
        backoffSpy.emit(snapshot(.error, detail: "网络不可达", kind: .transientNetwork)) // 第二次失败 → 新退避排程（delay 0.1s，任务在睡）
        try? await Task.sleep(nanoseconds: 5_000_000)
        backoffWake.prepareForSleep()   // 取消仍在睡眠的退避任务（取消路径须清条目）
        try? await Task.sleep(nanoseconds: 100_000_000) // 模拟真实休眠：给孤儿任务醒来的机会
        backoffWake.resumeAfterWake()
        let backoffRecovered = await waitSmokeUntil { backoffSpy.connections.count == 3 }
        check("D29b", "退避中休眠后唤醒仍恢复连接（无孤儿排程）", backoffRecovered)
        backoffWake.terminateAllSessions()

        // 回归：自愈决策只消费结构化 failureKind，与展示文案彻底解耦——
        // 文案改成任意内容（甚至空串）不影响重试/冲突窗口判定。
        let (decoupled, decoupledSpy) = make()
        decoupled.connect(configuration: config)
        decoupledSpy.emit(snapshot(.error, detail: "全新文案：文案重构回归验证", kind: .transientNetwork))
        let decoupledRetry = await waitSmokeUntil { decoupledSpy.connections.count == 2 }
        check("D30a", "重试判定不依赖文案（kind 正确即重试）", decoupledRetry)
        decoupledSpy.emit(snapshot(.error, detail: "", kind: .permanent))
        let permanentCount = decoupledSpy.connections.count
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("D30b", "permanent 不重试（即使文案看似瞬态错误）",
              decoupledSpy.connections.count == permanentCount && !decoupled.isActive(profileID: profile.id))
        decoupledSpy.emit(snapshot(.error, detail: "任意文案", kind: .remoteBindConflict))
        let conflictRetry = await waitSmokeUntil { decoupledSpy.connections.count == permanentCount + 1 }
        check("D30c", "冲突窗口判定不依赖文案（kind 正确即限时重试）", conflictRetry)
        decoupled.terminateAllSessions()
        let (cancel, cancelSpy) = make()
        cancel.connect(configuration: config)
        cancel.onEvent = { event in
            if case .snapshot(let state) = event, state.phase == .reconnecting { cancel.disconnect(profileID: state.profileId) }
        }
        cancelSpy.emit(snapshot(.error, detail: "网络不可达", kind: .transientNetwork))
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D25", "重连事件中同步断开也无残留恢复任务", cancelSpy.connections.count == 1 && !cancel.isActive(profileID: profile.id))
        cancel.onEvent = nil
        cancel.terminateAllSessions()

        let remote = SmokeRemoteProber(outcome: .verified(statusCode: 200))
        let base = SSHTunnelCoordinator(processFactory: SmokeSSHFactory(), localProber: SmokeLocalProber(outcome: .verified(statusCode: 200)),
            remoteProber: remote, secrets: InMemoryPasswordStore())
        base.graceSeconds = 0.01; base.remoteProbeCooldown = 0
        var baseLatest: TunnelSnapshot?
        base.onEvent = { if case .snapshot(let value) = $0 { baseLatest = value } }
        base.connect(configuration: config)
        _ = await waitSmokeUntil { baseLatest?.phase == .connected }
        let beforeLocal = remote.callCount
        base.runLocalHealthCheck(profileID: profile.id)
        _ = await waitSmokeUntil { baseLatest?.humanReadableDetail.contains("本地健康检查完成") == true }
        check("D26", "生产本地轻量检查不启动远端 SSH", remote.callCount == beforeLocal)
        remote.outcome = .unknown(reason: "timeout")
        base.runHealthCheck(profileID: profile.id)
        _ = await waitSmokeUntil { baseLatest?.phase == .degraded }
        check("D27", "周期远端无法验证时清除旧绿色结论", baseLatest?.phase == .degraded && baseLatest?.remoteProbeVerified == nil)
        remote.outcome = .authRequired(detail: "服务器主机密钥未通过校验")
        base.runHealthCheck(profileID: profile.id)
        _ = await waitSmokeUntil { baseLatest?.phase == .authRequired }
        check("D28", "周期认证失败终止隧道并停止继续探测", baseLatest?.phase == .authRequired && baseLatest?.sshProcessRunning == false && !base.isActive(profileID: profile.id))
        base.terminateAllSessions()

        var dynamicProfile = profile
        dynamicProfile.connectionMode = .reverseDynamic
        dynamicProfile.httpAdapterEnabled = false // isolate the SOCKS-only lifecycle
        let dynamicFactory = SmokeSSHFactory()
        let dynamicLocal = SmokeLocalProber(outcome: .connectionRefused)
        let dynamicRemote = SmokeRemoteProber(outcome: .verified(statusCode: 401))
        let dynamic = SSHTunnelCoordinator(
            processFactory: dynamicFactory,
            localProber: dynamicLocal,
            remoteProber: dynamicRemote,
            secrets: InMemoryPasswordStore()
        )
        dynamic.graceSeconds = 0.01
        dynamic.remoteProbeCooldown = 0
        var dynamicLatest: TunnelSnapshot?
        dynamic.onEvent = { if case .snapshot(let value) = $0 { dynamicLatest = value } }
        dynamic.connect(configuration: TunnelConfiguration(profile: dynamicProfile, localEndpoint: nil))
        let dynamicConnected = await waitSmokeUntil { dynamicLatest?.phase == .connected }
        let dynamicForward = dynamicFactory.lastArguments.firstIndex(of: "-R")
        check("N01", "動態 SOCKS5 在無本地端點時跳過本地探測並驗證 SOCKS 远端请求",
              dynamicConnected && dynamicLocal.callCount == 0
              && dynamicRemote.lastRemotePort == 17_890 && dynamicRemote.lastProtocol == .socks5
              && dynamicLatest?.effectiveMode == .reverseDynamic
              && dynamicLatest?.networkReachability == true
              && dynamicForward.map { dynamicFactory.lastArguments[$0 + 1] == "127.0.0.1:17890" } == true)
        dynamic.disconnect(profileID: dynamicProfile.id)
        dynamic.terminateAllSessions()

        var automaticProfile = profile
        automaticProfile.connectionMode = .automatic
        automaticProfile.httpAdapterEnabled = false // isolate the SOCKS-only fallback
        let automaticFactory = SmokeSSHFactory()
        let automaticLocal = SmokeLocalProber(outcome: .connectionRefused)
        let automaticRemote = SmokeRemoteProber(outcome: .verified(statusCode: 401))
        let automatic = SSHTunnelCoordinator(
            processFactory: automaticFactory,
            localProber: automaticLocal,
            remoteProber: automaticRemote,
            secrets: InMemoryPasswordStore()
        )
        automatic.graceSeconds = 0.01
        automatic.remoteProbeCooldown = 0
        var automaticLatest: TunnelSnapshot?
        automatic.onEvent = { if case .snapshot(let value) = $0 { automaticLatest = value } }
        automatic.connect(configuration: TunnelConfiguration(profile: automaticProfile, localEndpoint: nil))
        let automaticConnected = await waitSmokeUntil { automaticLatest?.phase == .connected }
        check("N02", "自动模式未发现本地端点后回退到动态 SOCKS5",
              automaticConnected && automaticLocal.callCount == 0
              && automaticLatest?.effectiveMode == .reverseDynamic
              && automaticLatest?.selectionReason?.contains("未发现") == true
              && automaticRemote.lastProtocol == .socks5)
        automatic.disconnect(profileID: automaticProfile.id)
        automatic.terminateAllSessions()

        let failedCandidateFactory = SmokeSSHFactory()
        let failedCandidateLocal = SmokeLocalProber(outcome: .connectionRefused)
        let failedCandidateRemote = SmokeRemoteProber(outcome: .verified(statusCode: 401))
        let failedCandidate = SSHTunnelCoordinator(
            processFactory: failedCandidateFactory,
            localProber: failedCandidateLocal,
            remoteProber: failedCandidateRemote,
            secrets: InMemoryPasswordStore()
        )
        failedCandidate.graceSeconds = 0.01
        failedCandidate.remoteProbeCooldown = 0
        var failedCandidateLatest: TunnelSnapshot?
        failedCandidate.onEvent = { if case .snapshot(let value) = $0 { failedCandidateLatest = value } }
        failedCandidate.connect(configuration: TunnelConfiguration(profile: automaticProfile, localEndpoint: endpoint))
        let autoFallback = await waitSmokeUntil { failedCandidateLatest?.phase == .connected }
        check("N03a", "自动模式本地协议实测失败后切换动态 SOCKS5",
              autoFallback && failedCandidateLocal.callCount == 1
              && failedCandidateRemote.lastProtocol == .socks5
              && failedCandidateLatest?.effectiveMode == .reverseDynamic
              && failedCandidateLatest?.selectionReason?.contains("未通过实测") == true)
        failedCandidate.disconnect(profileID: automaticProfile.id)
        failedCandidate.terminateAllSessions()

        var staticProfile = profile
        staticProfile.connectionMode = .staticForward
        let staticLocal = SmokeLocalProber(outcome: .verified(statusCode: 200))
        let staticFactory = SmokeSSHFactory()
        var staticLatest: TunnelSnapshot?
        let staticCoordinator = SSHTunnelCoordinator(
            processFactory: staticFactory,
            localProber: staticLocal,
            remoteProber: SmokeRemoteProber(outcome: .verified(statusCode: 200)),
            secrets: InMemoryPasswordStore()
        )
        staticCoordinator.graceSeconds = 0.01
        staticCoordinator.onEvent = { if case .snapshot(let value) = $0 { staticLatest = value } }
        staticCoordinator.connect(configuration: TunnelConfiguration(profile: staticProfile, localEndpoint: nil))
        let staticRejected = await waitSmokeUntil { staticLatest?.phase == .degraded }
        check("N03", "显式静态模式缺少本地端点时不切换动态模式",
              staticRejected && staticFactory.handles.isEmpty && staticLocal.callCount == 0)
        staticCoordinator.terminateAllSessions()

        var bPlusProfile = profile
        bPlusProfile.connectionMode = .reverseDynamic
        let bPlusRemote = SmokeRemoteProber(outcome: .verified(statusCode: 401))
        let bPlusFactory = SmokeSSHFactory()
        let bPlusEntry = SmokeHTTPEntry()
        let bPlus = SSHTunnelCoordinator(
            processFactory: bPlusFactory,
            localProber: SmokeLocalProber(outcome: .connectionRefused),
            remoteProber: bPlusRemote,
            secrets: InMemoryPasswordStore(),
            httpEntryFactory: HTTPEntryRelayFactory(make: { bPlusEntry })
        )
        bPlus.graceSeconds = 0.01
        bPlus.remoteProbeCooldown = 0
        var bPlusLatest: TunnelSnapshot?
        bPlus.onEvent = { if case .snapshot(let value) = $0 { bPlusLatest = value } }
        bPlus.connect(configuration: TunnelConfiguration(profile: bPlusProfile, localEndpoint: nil))
        let bPlusConnected = await waitSmokeUntil { bPlusLatest?.phase == .connected }
        let bPlusArgs = bPlusFactory.lastArguments
        let bPlusForwards = bPlusArgs.indices.filter { bPlusArgs[$0] == "-R" }.map { bPlusArgs[$0 + 1] }
        check("N04", "B+ 在 SOCKS5 验活后单独验证 HTTP CONNECT 入口，转发只绑回环",
              bPlusConnected && bPlusRemote.history.map { $0.1 } == [.socks5, .http]
              && bPlusEntry.starts == 1 && bPlusLatest?.httpAdapterStatus == .verified
              && bPlusLatest?.remoteProbeVerified == true
              && bPlusForwards.count == 2 && bPlusForwards.allSatisfy { $0.hasPrefix("127.0.0.1:") })
        bPlus.disconnect(profileID: bPlusProfile.id)
        let bPlusEntryStopped = await waitSmokeUntil { bPlusEntry.stopped }
        check("N04b", "断开即停本地入口（无远端清理语义）", bPlusEntryStopped)
        bPlus.terminateAllSessions()

        let noEntryFactory = SSHTunnelCoordinator(
            processFactory: SmokeSSHFactory(),
            localProber: SmokeLocalProber(outcome: .connectionRefused),
            remoteProber: SmokeRemoteProber(outcome: .verified(statusCode: 401)),
            secrets: InMemoryPasswordStore()
        )
        noEntryFactory.graceSeconds = 0.01
        noEntryFactory.remoteProbeCooldown = 0
        var noEntryLatest: TunnelSnapshot?
        noEntryFactory.onEvent = { if case .snapshot(let value) = $0 { noEntryLatest = value } }
        noEntryFactory.connect(configuration: TunnelConfiguration(profile: bPlusProfile, localEndpoint: nil))
        let socksOnly = await waitSmokeUntil { noEntryLatest?.phase == .connected }
        check("N05", "未装配 HTTP 入口时如实说明，SOCKS5 主路径保持已验证",
              socksOnly && noEntryLatest?.remoteProbeVerified == true
              && noEntryLatest?.httpAdapterStatus == .notRequested)
        noEntryFactory.disconnect(profileID: bPlusProfile.id)
        noEntryFactory.terminateAllSessions()

        var mixedProfile = profile
        mixedProfile.connectionMode = .staticForward
        let mixedEndpoint = LocalProxyEndpoint(host: "127.0.0.1", port: 8890, protocol: .mixed, origin: .manual)
        let mixedLocal = SmokeLocalProber(outcome: .verified(statusCode: 200))
        let mixedRemote = SmokeRemoteProber(outcome: .verified(statusCode: 200))
        let mixedCoordinator = SSHTunnelCoordinator(
            processFactory: SmokeSSHFactory(), localProber: mixedLocal, remoteProber: mixedRemote,
            secrets: InMemoryPasswordStore()
        )
        mixedCoordinator.graceSeconds = 0.01
        mixedCoordinator.remoteProbeCooldown = 0
        var mixedLatest: TunnelSnapshot?
        mixedCoordinator.onEvent = { if case .snapshot(let value) = $0 { mixedLatest = value } }
        mixedCoordinator.connect(configuration: TunnelConfiguration(profile: mixedProfile, localEndpoint: mixedEndpoint))
        let mixedConnected = await waitSmokeUntil { mixedLatest?.phase == .connected }
        check("N06", "静态 Mixed 上游分别完成 HTTP 与 SOCKS5 探测",
              mixedConnected && mixedLocal.callCount == 2 && mixedRemote.lastProtocol == .mixed)
        mixedCoordinator.disconnect(profileID: mixedProfile.id)
        mixedCoordinator.terminateAllSessions()

        var policy = ConnectionNotificationPolicy()
        let now = Date()
        // shouldSend 只判断不记账；markSent 由发送成功方调用（失败不消耗冷却）
        let firstAllowed = policy.shouldSend(profileID: profile.id, now: now)
        policy.markSent(profileID: profile.id, now: now)
        let secondBlocked = !policy.shouldSend(profileID: profile.id, now: now.addingTimeInterval(10))
        policy.markSent(profileID: profile.id, now: now.addingTimeInterval(301))
        let thirdAllowed = policy.shouldSend(profileID: profile.id, now: now.addingTimeInterval(602))
        check("D12", "通知按服务器去重并冷却，冷却在发送成功后记账",
              firstAllowed && secondBlocked && thirdAllowed)
        check("D13", "通知不携带连接地址或身份", ConnectionNotificationPolicy.message(for: .authRequired)?.contains("test.invalid") == false
              && ConnectionNotificationPolicy.message(for: .connected) == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ProxyBridgeRuntime-\(UUID())")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = ProfileRepository(directoryURL: directory)
        var startup = profile; startup.connectAtLaunch = true
        var ordinary = profile; ordinary.id = UUID(); ordinary.connectAtLaunch = false
        try? repository.save(ProfilesDocument(schemaVersion: 1, profiles: [startup, ordinary], currentProfileId: ordinary.id))
        let startupSpy = RuntimeTunnelSpy()
        let detector = MockProxyDetector(); detector.simulatedLatency = 0.01
        let system = RuntimeSystemSpy()
        let model = AppViewModel(profileStore: repository, settingsStore: AppSettingsStore(directoryURL: directory),
            tunnel: startupSpy, proxyDetector: detector, logStore: LogStore(), secrets: InMemoryPasswordStore(), systemServices: system)
        _ = await waitSmokeUntil { !startupSpy.connections.isEmpty }
        check("D14", "启动只连接明确勾选的服务器", startupSpy.connections.map { $0.profile.id } == [startup.id])
        check("D15", "启动不擅自请求通知授权", system.requests == 0)
        model.requestNotificationPermission()
        _ = await waitSmokeUntil { system.requests == 1 }
        check("D16", "通知授权由用户操作触发", system.requests == 1)
        model.setLaunchAtLogin(true)
        _ = await waitSmokeUntil { !model.changingLoginState }
        check("D17", "登录项等待批准时如实显示", model.loginLaunchEnabled && model.loginStatusDescription.contains("等待系统授权"))
        model.setLaunchAtLogin(false)
        _ = await waitSmokeUntil { !model.changingLoginState }
        system.loginShouldFail = true
        model.setLaunchAtLogin(true)
        _ = await waitSmokeUntil { !model.changingLoginState }
        check("D18", "登录项注册失败不保存为已启用", !model.loginLaunchEnabled && !model.settings.launchAtLoginRequested
              && model.loginStatusDescription.contains("失败"))
        startupSpy.onEvent?(.passwordPromptRequested(profileID: startup.id))
        startupSpy.onEvent?(.passwordPromptRequested(profileID: ordinary.id))
        model.submitPassword(UUID().uuidString, remember: false)
        check("D19", "多个服务器密码请求依次呈现，不覆盖前一请求", model.pendingPasswordProfileId == ordinary.id)
        model.cancelPasswordPrompt()
        check("D20", "取消密码后清理输入卡", model.pendingPasswordProfileId == nil)
        var failure = TunnelSnapshot.idle(startup.id)
        failure.phase = .error; failure.humanReadableDetail = "网络不可达"; failure.failureKind = .transientNetwork
        startupSpy.emit(failure)
        let notified = await waitSmokeUntil { system.notifications.count == 1 }
        failure.humanReadableDetail = "网络不可达：再次失败"
        startupSpy.emit(failure)
        try? await Task.sleep(nanoseconds: 30_000_000)
        check("D21", "实际通知链路合并重复异常", notified && system.notifications.count == 1)
        startupSpy.disconnect(profileID: startup.id)
        model.degradedNotificationDelaySeconds = 0.04
        var degraded = TunnelSnapshot.idle(startup.id)
        degraded.phase = .degraded
        startupSpy.emit(degraded)
        startupSpy.disconnect(profileID: startup.id)
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("D22", "用户断开取消待发的持续降级通知", system.notifications.count == 1)
        model.updateSettings { $0.showNotifications = false }
        startupSpy.emit(failure)
        try? await Task.sleep(nanoseconds: 30_000_000)
        check("D23", "关闭通知后不发送并清理原提醒", system.notifications.isEmpty)
        let trust = RuntimeHostKeyTrust()
        let prompt = HostKeyPromptCoordinator(service: trust, logStore: model.logStore)
        var unknown = TunnelSnapshot.idle(ordinary.id)
        unknown.phase = .authRequired
        unknown.hostKeyNeedsTrust = true
        prompt.observe(unknown)
        prompt.scan(ordinary)
        let fetched = await waitSmokeUntil { prompt.state == .fetched(trust.records) }
        var edited = ordinary
        edited.sshPort = ordinary.sshPort == 22 ? 2222 : 22
        check("D23a", "修改端口后禁止使用旧指纹", fetched && !prompt.confirm(edited) && trust.writes == 0)
        prompt.scan(ordinary)
        prompt.dismiss()
        prompt.observe(unknown)
        await Task.yield()
        check("D23b", "取消扫描后旧结果不能覆盖同一服务器的新提示", prompt.state == .idle && trust.writes == 0)
        prompt.scan(ordinary)
        let rescanned = await waitSmokeUntil { prompt.state == .fetched(trust.records) }
        check("D23c", "重新扫描后仅允许确认一次", rescanned && prompt.confirm(ordinary) && !prompt.confirm(ordinary) && trust.writes == 1)
        var live = TunnelSnapshot.idle(startup.id)
        live.phase = .connected
        live.sshProcessRunning = true
        startupSpy.emit(live)
        let since = model.connectedSince[startup.id]
        live.phase = .degraded
        startupSpy.emit(live)
        check("D23d", "同一 SSH 会话降级后持续计时", since != nil && model.connectedSince[startup.id] == since)
        startupSpy.disconnect(profileID: startup.id)
        check("D23e", "断开连接清除会话起点", model.connectedSince[startup.id] == nil)
        model.shutdown()
    }
}

@MainActor
private final class RuntimeHostKeyTrust: HostKeyTrustProviding {
    let records = [HostKeyRecord(hostField: "test.invalid", keyType: "ssh-ed25519", keyBlob: "AAAA", fingerprint: "SHA256:test")]
    var writes = 0
    func scan(host: String, port: Int) async -> [HostKeyRecord] { records }
    func trust(_ records: [HostKeyRecord]) -> Bool { writes += 1; return true }
}
