import Foundation
import CryptoKit

// P0/P1/P2 功能冒烟检查（本地 CLI 可执行；与 XCTest 互补，覆盖生产装配链路）

extension SmokeMain {

    /// 自包含隧道替身：记录系统断开/重连语义（网络恢复与模式升级用）。
    /// connectOutcome：注入 connect 的即时结局快照（如端口冲突 error）；nil = 默认 connected。
    final class FeatureTunnelSpy: TunnelService {
        var onEvent: (@MainActor (TunnelEvent) -> Void)?
        var connectOutcome: TunnelSnapshot?
        private let lock = NSLock()
        private var connectLog: [TunnelConfiguration] = []
        private var systemDisconnects: [String] = []
        private var activeIDs: Set<UUID> = []
        func connect(configuration: TunnelConfiguration) {
            lock.lock(); connectLog.append(configuration); activeIDs.insert(configuration.profile.id); lock.unlock()
            if let outcome = connectOutcome {
                onEvent?(.snapshot(outcome))
                return
            }
            var snap = TunnelSnapshot.idle(configuration.profile.id)
            snap.phase = .connected
            snap.sshProcessRunning = true
            snap.remoteProbeVerified = true
            onEvent?(.snapshot(snap))
        }
        func disconnect(profileID: UUID) {
            lock.lock(); activeIDs.remove(profileID); lock.unlock()
            onEvent?(.snapshot(.idle(profileID)))
        }
        func disconnectForSystemReason(profileID: UUID, reason: String) {
            lock.lock(); systemDisconnects.append(reason); activeIDs.remove(profileID); lock.unlock()
            onEvent?(.snapshot(.idle(profileID)))
        }
        func runHealthCheck(profileID: UUID) {}
        func isActive(profileID: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return activeIDs.contains(profileID) }
        func terminateAllSessions() { lock.lock(); activeIDs.removeAll(); lock.unlock() }
        func submitPassword(profileID: UUID, password: String, remember: Bool) {}
        func cancelPasswordPrompt(profileID: UUID) {}
        var connects: [TunnelConfiguration] { lock.lock(); defer { lock.unlock() }; return connectLog }
        var systemReasons: [String] { lock.lock(); defer { lock.unlock() }; return systemDisconnects }
    }

    @MainActor
    static func featureChecks() async {
        // F01 分类器：未知主机（TOFU）vs 密钥变化（不提供一键信任）
        let unknown = SSHErrorClassifier.classify(exitCode: 255, stderr: "Host key verification failed.\r\n")
        if case .hostKeyUnknown = unknown { check("F01a", "未知主机归类为可引导 TOFU", true) }
        else { check("F01a", "未知主机归类为可引导 TOFU", false) }
        let changed = SSHErrorClassifier.classify(
            exitCode: 255,
            stderr: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\r\nHost key verification failed.\r\n"
        )
        if case .authRequired = changed { check("F01b", "密钥变化不得提供一键信任（潜在劫持信号）", true) }
        else { check("F01b", "密钥变化不得提供一键信任（潜在劫持信号）", false) }

        // F02 keyscan 解析 + 指纹格式 + trust 幂等（真实临时文件）
        let scan = """
        # host SSH-2.0-OpenSSH_9.6
        [10.11.154.192]:20064 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
        [10.11.154.192]:20064 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
        [10.11.154.192]:20064 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD
        """
        let command = await HostKeyCommand.run(executable: "/bin/sh", arguments: ["-c",
            "printf '%0131072d' 0 >&2; printf '%0131072d' 0; printf end; exit 7"], timeout: 4)
        check("HK01", "指纹子进程大输出和非零退出状态均可收集",
              command?.status == 7 && command?.stdout.count == 131075 && command?.stdout.hasSuffix("end") == true)
        let start = ContinuousClock.now
        let timeout = await HostKeyCommand.run(executable: "/bin/sh", arguments: ["-c", "sleep 2 & printf partial"], timeout: 0.15)
        check("HK02", "继承管道的后代不会拖住指纹扫描", timeout == nil && start.duration(to: .now) < .seconds(1.5))
        let cancelled = Task { await HostKeyCommand.run(executable: "/bin/sleep", arguments: ["3"], timeout: 4) }
        try? await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        let result = await cancelled.value
        check("HK03", "取消指纹子进程时及时结束等待", result == nil && start.duration(to: .now) < .seconds(2))
        let records = HostKeyTrustService.parseKeyScanOutput(scan)
        check("F02a", "keyscan 解析去重并 ed25519 优先",
              records.count == 2 && records.first?.keyType == "ssh-ed25519" && records.first?.hostField == "[10.11.154.192]:20064")
        check("F02b", "指纹为 SHA256: 且无 padding",
              records.allSatisfy { $0.fingerprint.hasPrefix("SHA256:") && !$0.fingerprint.contains("=") })
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeHK-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("known_hosts")
        let trust = HostKeyTrustService(knownHostsURL: file)
        check("F02c", "trust 写入 known_hosts 并幂等",
              trust.trust(records) && trust.trust(records)
                && ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").count == 2)

        do {
            let source = dir.appendingPathComponent("download")
            try Data([1]).write(to: source)
            let first = try DMGUpdateInstaller.moveDownload(source, to: dir)
            try Data([2]).write(to: source)
            let second = try DMGUpdateInstaller.moveDownload(source, to: dir)
            check("UP01", "同秒完成的两个更新保留各自的文件", first != second
                  && (try? Data(contentsOf: first)) == Data([1]) && (try? Data(contentsOf: second)) == Data([2]))
        } catch { check("UP01", "移动临时下载", false) }
        for success in [true, false] {
            var values: [Double] = []
            let progress = Progress(totalUnitCount: 4)
            let reporter = DMGUpdateInstaller.DownloadProgress { values.append($0) }
            reporter.observe(progress)
            await Task.detached { progress.completedUnitCount = 2 }.value
            let received = await waitSmokeUntil { values == [0.5] }
            reporter.report(0.3)
            reporter.report(1)
            reporter.finish(success: success)
            reporter.report(0.8)
            reporter.finish(success: true)
            check(success ? "UP02" : "UP03", "下载进度单调且仅在文件保存成功后完成",
                  received && values == (success ? [0.5, 1] : [0.5]))
        }

        // F03 版本比较（不误报）
        check("F03", "语义化版本比较：1.10.0>1.9.0、相同不报、畸形不报",
              Version.isNewer(candidate: "1.10.0", current: "1.9.0")
                && !Version.isNewer(candidate: "1.3.0", current: "1.3.0")
                && !Version.isNewer(candidate: "latest", current: "1.3.0"))

        // F04 ssh config 解析（= 分隔、大小写、通配跳过）
        let config = """
        Host gpu
          HostName 10.11.154.192
          Port=20064
          user sunyun
          IdentityFile ~/.ssh/id_ed25519
        Host *
          ForwardAgent yes
        """
        let entries = SSHConfigParser.parse(config)
        check("F04", "ssh config 解析核心指令并跳过通配",
              entries.count == 1 && entries[0].hostName == "10.11.154.192"
                && entries[0].port == 20064 && entries[0].user == "sunyun"
                && entries[0].identityFile == "~/.ssh/id_ed25519")

        // F04b Include 展开（1.10.0）：被包含 Host 按位置导入、不可读跳过、环引用不重复
        let includeConfig = "Host main\n  HostName 10.0.0.1\n\nInclude inc.conf missing.conf\n\nHost tail\n  HostName 10.0.0.2\n"
        let includedEntries = SSHConfigParser.parse(includeConfig, includeResolver: { raw in
            raw == "inc.conf" ? (raw, "Host from-inc\n  HostName 10.9.0.1\n\nInclude inc.conf\n") : nil
        })
        check("F04b", "Include 展开：按位置导入、缺文件跳过、自引用不重复",
              includedEntries.map(\.alias) == ["main", "from-inc", "tail"]
                && includedEntries.first { $0.alias == "from-inc" }?.hostName == "10.9.0.1")

        // F05 旧 settings.json 兼容
        let sdir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeS-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: sdir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sdir) }
        try? Data("{\"showNotifications\":false,\"remoteCheckIntervalSeconds\":30}".utf8)
            .write(to: sdir.appendingPathComponent("settings.json"))
        let store = AppSettingsStore(directoryURL: sdir)
        let settings = store.load()
        check("F05", "旧 settings 缺新字段不判损坏且取默认",
              !store.lastLoadWasCorrupted && settings.showNotifications == false
                && settings.remoteCheckIntervalSeconds == 30 && settings.checkForUpdates
                && settings.language == .system)

        let settingsURL = sdir.appendingPathComponent("settings.json")
        let broken = Data("{broken".utf8)
        try? broken.write(to: settingsURL)
        let protected = AppSettingsStore(directoryURL: sdir) { _, _ in throw CocoaError(.fileWriteNoPermission) }
        _ = protected.load()
        let saveRejected = (try? protected.save(.defaults())) == nil
        check("F05b", "设置隔离失败时保护原文件", protected.lastLoadStatus == .quarantineFailed
              && saveRejected && (try? Data(contentsOf: settingsURL)) == broken)
        _ = store.load()
        check("F05c", "正常隔离后恢复设置写入", store.lastLoadStatus == .quarantined
              && (try? store.save(settings)) != nil && store.load() == settings)

        var stats = TCPRelay.Statistics(profileID: UUID(), sessionID: UUID())
        stats.start(port: 7890, now: 0)
        let idleInterval = stats.interval
        let resumed = stats.record(upload: true, count: 120, now: 5_000_000_000)
        stats.tick(connections: 1, now: 6_000_000_000)
        check("RT01", "空闲降频后首次传输恢复每秒采样，速率排除空闲时间",
              idleInterval == 5 && resumed && stats.interval == 1 && stats.value.uploadRate == 120)
        stats.tick(connections: 1, now: 7_000_000_000)
        let idleAgain = stats.interval == 5 && stats.value.uploadRate == 0
        _ = stats.record(upload: false, count: 17, now: 8_000_000_000)
        stats.stop()
        check("RT02", "无流量的长连接也降频，停止时保留最后一批字节",
              idleAgain && !stats.value.isRunning && stats.value.uploadBytes == 120 && stats.value.downloadBytes == 17)

        // F06 ManagedTunnelService 网络恢复：退避中的立即重连、活跃的回收重建、未开自动重连的不动
        await networkRestorationChecks()

        // F06c 受控重建与自动重连解耦（1.10.0）：autoRepairEnabled 独立生效
        await autoRepairChecks()

        // F07 动态→静态回升（连续两次验证同一端点才升级）
        await upgradeChecks()

        // F08 L10n：三态显式断言绝对值（与宿主系统语言无关）
        L10n.apply(.chinese)
        let zh = TunnelStatusPresentation.overall(for: TunnelSnapshot.idle(UUID()))
        L10n.apply(.english)
        let en = TunnelStatusPresentation.overall(for: TunnelSnapshot.idle(UUID()))
        L10n.apply(.chinese)
        check("F08", "L10n：中文原样、英文查表、回退安全",
              zh.title == "未连接" && en.title == "Not connected"
                && L10n.t("不存在的句子") == "不存在的句子")
        // F08b 1.10.0 新键英文翻译（共享组件内嵌 L10n 后的覆盖面抽检）
        L10n.apply(.english)
        let enNew = ["自动修复": "Auto-repair", "三步连上第一台服务器": "Connect your first server in three steps",
                     "SSH 主机": "SSH host", "确定删除服务器「": "Delete server “", "概览": "Overview",
                     "跟随系统": "System", "已保存": "Saved", "还原修改": "Revert changes", "已复制": "Copied",
                     "未保存": "Unsaved", "出于安全考虑，仅支持本机回环地址": "Loopback addresses only for security",
                     "动态 SOCKS5": "Dynamic SOCKS5", "当前首选": "Active choice", "连接与自愈": "Connection & self-healing",
                     "已清空视图（磁盘日志保留）": "View cleared (disk log kept)", "已应用": "Applied"]
            .allSatisfy { L10n.t($0.key) == $0.value }
        L10n.apply(.chinese)
        check("F08b", "L10n：1.10.0+ 新增静态文案英文查表覆盖", enNew)

        // F09 安装指引：不含危险命令，含主流包管理器（HTTP 入口零远端依赖，curl 是唯一远端依赖）
        let curlHint = RemoteCommandTemplate.installHintCommands(component: .curl)
        let dangerous = ["rm -rf", "curl | sh", "wget", "sudo su"]
        check("F09", "安装指引覆盖 apt/dnf 且无危险命令",
              curlHint.contains("apt-get install -y curl") && curlHint.contains("dnf install -y curl")
                && !dangerous.contains { curlHint.contains($0) })

        // F10/F11 远端端口冲突：窗口内自动重试，窗口后停止
        await bindConflictChecks()

        // F12–F14 远端残留诊断清理
        await janitorChecks()

        // F16 日志落盘：真实文件写入、脱敏、轮转、内存构造不触碰磁盘
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeLog-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logDir) }
        let persistStore = LogStore.live(directoryURL: logDir)
        persistStore.append(raw: "sunyun@10.11.154.192 Bearer abcdef1234567890", level: .warning)
        let logFile = logDir.appendingPathComponent("app.log")
        // 磁盘写入在串行后台队列：等待落盘完成再断言
        let logText = await waitSmokeUntilFile(logFile, contains: "ProxyBridge 启动") ? ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "") : ""
        persistStore.fileSizeLimit = 64
        persistStore.append(raw: "rotate-trigger", level: .info)
        _ = await waitSmokeUntilFile(logFile, contains: "rotate-trigger")
        let rotatedText = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        let memoryStore = LogStore()
        memoryStore.append(raw: "memory-only", level: .info)
        // 磁盘审计日志不得明文保留身份类信息（用户@主机/IP）：入库即全量脱敏
        check("F16", "日志落盘：身份与凭据不落盘、超限轮转归档、内存构造不触碰磁盘",
              !logText.contains("10.11.154.192") && !logText.contains("sunyun@") && !logText.contains("abcdef1234567890")
                && FileManager.default.fileExists(atPath: logDir.appendingPathComponent("app.log.1").path)
                && rotatedText.contains("rotate-trigger")
                && memoryStore.fileURL == nil)

        // F17 出口 IP 指纹：解析 + 真实 curl（无代理端口 → 如实 nil，不猜测）
        check("F17", "出口 IP 解析：IPv4/IPv6 合法、HTML/非法值拒绝",
              CurlEgressIPProbe.parseIP("103.152.32.11\n") == "103.152.32.11"
                && CurlEgressIPProbe.parseIP("2606:4700::6810:85e5") == "2606:4700::6810:85e5"
                && CurlEgressIPProbe.parseIP("<html>x</html>") == nil
                && CurlEgressIPProbe.parseIP("999.1.1.1") == nil)
        let egressProbe = CurlEgressIPProbe(connectTimeoutSeconds: 1, maxTimeSeconds: 3)
        let refused = await egressProbe.probe(host: "127.0.0.1", port: 1, protocol: .http)
        check("F17b", "真实 curl：出口探测失败返回 nil（如实不猜测）", refused == nil)

        // F18 出口变化 → 活跃隧道立即重验（节点切换全自动闭环）
        await egressChangeChecks()

        // F19 单实例锁（真实 flock：第二次获取必须失败）。
        // 用临时路径：锁文件在固定路径时，本机若正运行着 ProxyBridge 实例
        // 会让首次 acquire 就失败，测试变成环境依赖；互斥语义用独立锁文件验证。
        let guardPath = FileManager.default.temporaryDirectory.appendingPathComponent("ProxyBridge-guard-\(UUID()).lock").path
        defer { try? FileManager.default.removeItem(atPath: guardPath) }
        check("F19", "单实例锁互斥（双开被拒，崩溃自动释放由内核保证）",
              SingleInstanceGuard.acquire(lockFilePath: guardPath)
                && !SingleInstanceGuard.acquire(lockFilePath: guardPath))

        // F20 孤儿 ssh 清扫特征（交互式 ssh 与无关进程不受影响）
        check("F20", "孤儿 ssh 特征匹配：仅本 App 的 -N + ExitOnForwardFailure 组合",
              LocalOrphanSweeper.matchesSignature(["-p", "20064", "-N", "-T", "-o", "ExitOnForwardFailure=yes", "u@h"])
                && !LocalOrphanSweeper.matchesSignature(["-p", "22", "u@h"])
                && !LocalOrphanSweeper.matchesSignature(["-N", "-o", "ServerAliveInterval=30", "u@h"])
                && !LocalOrphanSweeper.isOrphan(pid: ProcessInfo.processInfo.processIdentifier, uid: getuid()))

        // F21 更新安装：SHA 文本解析 + 真实文件校验
        let hex = String(repeating: "ab", count: 32)
        let payloadFile = FileManager.default.temporaryDirectory.appendingPathComponent("pb-smoke-\(UUID()).bin")
        try? Data("payload".utf8).write(to: payloadFile)
        defer { try? FileManager.default.removeItem(at: payloadFile) }
        let realDigest = SHA256.hash(data: Data("payload".utf8)).map { String(format: "%02x", $0) }.joined()
        let installer = DMGUpdateInstaller()
        let digestOK = DMGUpdateInstaller.parseSHA256Hex("\(hex)  ProxyBridge-x.dmg") == hex
            && DMGUpdateInstaller.parseSHA256Hex("bad file") == nil
        let verified = await installer.verify(file: payloadFile, expectedHex: realDigest)
        let rejected = !(await installer.verify(file: payloadFile, expectedHex: hex))
        check("F21", "更新校验：官方 .sha256 解析 + 真实摘要匹配/拒绝", digestOK && verified && rejected)

        // F22 业务探测目标清洗 + 传递到远端探测命令
        check("F22", "业务目标清洗：放行干净 http(s)，拒绝注入/非 http/超长",
              ServerProfile.sanitizedProbeTarget(" https://api.anthropic.com ") == "https://api.anthropic.com"
                && ServerProfile.sanitizedProbeTarget("https://x.com/a;rm -rf /") == nil
                && ServerProfile.sanitizedProbeTarget("https://x.com/$(id)") == nil
                && ServerProfile.sanitizedProbeTarget("ftp://x.com") == nil)
        let probeProfile = ServerProfile(name: "t", host: "h.example.com", sshPort: 22, username: "u", remotePort: 7890,
                                         probeTargetURL: "https://api.anthropic.com")
        let probeArgs = RemoteProbeCommand.arguments(profile: probeProfile, remotePort: 7890, protocol: .http,
                                                     urlString: probeProfile.probeTargetURL ?? CurlProxyProbe.verificationURL)
        // F22b 自定义业务目标进入远端探测命令
        check("F22b", "自定义业务目标进入远端探测命令",
              probeArgs.last?.contains("api.anthropic.com") == true)

        // F23 P0/P1 草稿多服务器切换保留 + 还原 + 复制瞬时反馈
        let draftDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeDraft-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: draftDir) }
        let draftModel = AppViewModel(
            profileStore: ProfileRepository(directoryURL: draftDir),
            settingsStore: AppSettingsStore(directoryURL: draftDir),
            tunnel: FeatureTunnelSpy(), proxyDetector: MockProxyDetector(),
            logStore: LogStore(), secrets: InMemoryPasswordStore()
        )
        L10n.apply(.chinese)
        let pa = ServerProfile(name: "A", host: "10.0.0.1", sshPort: 22, username: "u1", remotePort: 17891)
        let pb = ServerProfile(name: "B", host: "10.0.0.2", sshPort: 22, username: "u2", remotePort: 17892)
        draftModel.saveDraftProfile(pa)
        draftModel.saveDraftProfile(pb)
        draftModel.selectProfile(pa.id)
        draftModel.reloadEditorDraftFromCurrent()
        var modifiedA = draftModel.editorDraft
        modifiedA?.host = "10.9.9.9"
        draftModel.editorDraft = modifiedA
        draftModel.selectProfile(pb.id)
        let switchedToB = draftModel.editorDraft?.id == pb.id && draftModel.hasPendingDraft(for: pa.id)
        draftModel.selectProfile(pa.id)
        let restoredDraftA = draftModel.editorDraft?.host == "10.9.9.9"
        draftModel.revertDraft()
        let revertedA = draftModel.editorDraft?.host == pa.host && !draftModel.hasPendingDraft(for: pa.id)
        var copiedCommands: [String] = []
        draftModel.writeToPasteboard = { copiedCommands.append($0) }
        draftModel.copyRemoteCommandToPasteboard()
        let gotCopyFeedback = draftModel.copyFeedbackMessage == "已复制" && copiedCommands.count == 1
        check("F23", "多服务器草稿独立保留、切换、还原与复制反馈",
              switchedToB && restoredDraftA && revertedA && gotCopyFeedback)
    }

    @MainActor
    private static func egressChangeChecks() async {
        final class ScriptedDetector: ProxyDetectorService {
            var onStateChange: (@MainActor (ProxyDetectionState) -> Void)?
            func startObservingSystemChanges() -> Bool { true }
            func detect() {}
        }
        final class CountingTunnel: TunnelService {
            var onEvent: (@MainActor (TunnelEvent) -> Void)?
            private let lock = NSLock()
            private var checks: [UUID] = []
            var active: Set<UUID> = []
            func connect(configuration: TunnelConfiguration) { active.insert(configuration.profile.id) }
            func disconnect(profileID: UUID) { active.remove(profileID) }
            func runHealthCheck(profileID: UUID) {
                lock.lock(); checks.append(profileID); lock.unlock()
            }
            func isActive(profileID: UUID) -> Bool { active.contains(profileID) }
            func terminateAllSessions() { active.removeAll() }
            func submitPassword(profileID: UUID, password: String, remember: Bool) {}
            func cancelPasswordPrompt(profileID: UUID) {}
            var healthChecks: [UUID] { lock.lock(); defer { lock.unlock() }; return checks }
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeEg-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let spy = CountingTunnel()
        let detector = ScriptedDetector()
        let model = AppViewModel(
            profileStore: ProfileRepository(directoryURL: dir),
            settingsStore: AppSettingsStore(directoryURL: dir),
            tunnel: spy, proxyDetector: detector,
            logStore: LogStore(), secrets: InMemoryPasswordStore()
        )
        // 启动装载异步化：以「探针回调已挂接」为 wireServices 完成信号
        _ = await waitSmokeUntil { detector.onStateChange != nil }
        let profile = ServerProfile(name: "节点机", host: "10.0.0.3", sshPort: 22, username: "u", remotePort: 17891)
        model.saveDraftProfile(profile)
        let current = model.profiles[0]
        spy.active.insert(current.id)

        func push(egress: String?) {
            var state = ProxyDetectionState()
            state.candidates = [ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "127.0.0.1", port: 7897, protocol: .http, origin: .systemHTTP, verifiedAt: Date()),
                capability: .verified
            )]
            state.egressIP = egress
            detector.onStateChange?(state)
        }
        push(egress: "103.1.1.1")
        try? await Task.sleep(nanoseconds: 150_000_000)
        let firstQuiet = spy.healthChecks.isEmpty
        push(egress: "45.2.2.2")
        let rechecked = await waitSmokeUntil { spy.healthChecks.contains(current.id) }
        push(egress: "45.2.2.2")
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("F18", "出口 IP 变化（节点切换）→ 活跃隧道立即重验；首次与未变化不触发",
              firstQuiet && rechecked && spy.healthChecks.count == 1)
    }

    @MainActor
    private static func janitorChecks() async {
        // F12 解析与分类（活连接优先，绝不误杀）
        let sample = """
        PBJANITOR|17890|2206590|sshd|0|sshd: root@notty
        PBJANITOR|7890|2206110|privoxy|0|/usr/sbin/privoxy /root/.cache/proxybridge/privoxy-tok/config
        PBJANITOR|17890|3000|sshd|1|sshd: root@notty
        PBJANITOR|9999|4000|nginx|0|nginx: master
        """
        let holdings = RemoteJanitorScript.parseInspect(sample)
        check("F12", "诊断解析与分类：僵尸 sshd/自家 Privoxy 可清，活连接与他人进程不动",
              holdings.count == 4
                && holdings[0].kind == .staleSSHD && holdings[0].kind.isCleanable
                && holdings[1].kind == .ownedPrivoxy && holdings[1].kind.isCleanable
                && holdings[2].kind == .busy && !holdings[2].kind.isCleanable
                && holdings[3].kind == .thirdParty && !holdings[3].kind.isCleanable)

        // F13 脚本通过本机 POSIX shell 语法检查（生产将在 Linux 执行，语法同源）
        func shellParses(_ script: String) -> Bool {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ProxyBridge-janitor-\(UUID()).sh")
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
        let cleanTargets = [
            RemoteCleanTarget(pid: 111, expectedCommPrefix: "sshd"),
            RemoteCleanTarget(pid: 222, expectedCommPrefix: "privoxy"),
        ]
        check("F13", "远端诊断/清理脚本通过 POSIX shell 语法检查",
              shellParses(RemoteJanitorScript.inspectScript(ports: [17890, 7890]))
                && shellParses(RemoteJanitorScript.cleanScript(targets: cleanTargets, ports: [17890])))
        let cleanScript = RemoteJanitorScript.cleanScript(
            targets: [RemoteCleanTarget(pid: 111, expectedCommPrefix: "sshd")], ports: [17890])
        // 使用临时目录模拟 Linux 的 socket 表和 fd 链接，绝不读取本机进程表。
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            let fm = FileManager.default
            defer { try? fm.removeItem(at: fixture) }
            for path in ["proc/net", "proc/123/fd"] {
                try fm.createDirectory(at: fixture.appendingPathComponent(path), withIntermediateDirectories: true)
            }
            let rows = """
            0: 0100007F:45E2 0 0C 0 0 0 1 0 81
            1: 0100007F:1ED2 0 06 0 0 0 1 0 0
            2: 0100007F:0016 0 01 0 0 0 1 0 82
            """
            for (path, text) in [("net/tcp", rows), ("123/comm", "sshd"), ("123/cmdline", "sshd")] {
                try Data(text.utf8).write(to: fixture.appendingPathComponent("proc/" + path))
            }
            for inode in [81, 82] {
                try fm.createSymbolicLink(atPath: fixture.appendingPathComponent("proc/123/fd/\(inode)").path,
                                          withDestinationPath: "socket:[\(inode)]")
            }
            let script = RemoteJanitorScript.inspectScript(ports: [17890, 7890])
                .replacingOccurrences(of: "/proc/", with: "./proc/")
            let result = await HostKeyCommand.run(executable: "/bin/sh", arguments: ["-c",
                "cd \"$1\" || exit 1\n" + script, "fixture", fixture.path], timeout: 4)
            let found = RemoteJanitorScript.parseInspect(result?.stdout ?? "")
            check("F13c", "多端口保留非监听状态，其他端口存在活连接时禁止清理",
                  result?.status == 0 && found.count == 2
                  && found.contains { $0.pid == 123 && $0.port == 17890 && $0.kind == .busy && $0.state == "0C" }
                  && found.contains { $0.pid == 0 && $0.port == 7890 && $0.state == "06" })
        } catch { check("F13c", "创建本地模拟进程表", false) }
        check("F13d", "清理脚本 kill 前按 /proc 复核 comm，防 PID 复用误杀",
              cleanScript.contains("/proc/$pid/comm")
                && cleanScript.contains("111:sshd"))
        check("F13b", "清理结果解析", RemoteJanitorScript.parseClean("PBJANITOR|FREED|17890\nPBJANITOR|STILL|7890")
                == RemoteCleanOutcome(freedPorts: [17890], stillHeldPorts: [7890]))

        // F14 集成：冲突快照自动诊断 → 确认清理 → 自动重连（替身注入）
        final class SmokeJanitor: RemoteJanitorProviding {
            var holdings: [RemotePortHolding]? = [
                RemotePortHolding(port: 17890, pid: 2206590, comm: "sshd", established: false, cmdline: "sshd: root@notty"),
                RemotePortHolding(port: 7890, pid: 2206110, comm: "privoxy", established: false,
                                  cmdline: "/usr/sbin/privoxy /root/.cache/proxybridge/privoxy-tok/config"),
            ]
            var outcome: RemoteCleanOutcome? = RemoteCleanOutcome(freedPorts: [17890, 7890], stillHeldPorts: [])
            func inspect(profile: ServerProfile, ports: [Int], password: String?) async -> [RemotePortHolding]? { holdings }
            func clean(profile: ServerProfile, targets: [RemotePortHolding], password: String?) async -> RemoteCleanOutcome? { outcome }
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeJan-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let janitor = SmokeJanitor()
        let spy = FeatureTunnelSpy()
        let model = AppViewModel(
            profileStore: ProfileRepository(directoryURL: dir),
            settingsStore: AppSettingsStore(directoryURL: dir),
            tunnel: spy, proxyDetector: MockProxyDetector(),
            logStore: LogStore(), secrets: InMemoryPasswordStore(),
            remoteJanitor: janitor
        )
        // 启动装载异步化：等待 wireServices 挂接完成后再注入快照
        _ = await waitSmokeUntil { spy.onEvent != nil }
        var profile = ServerProfile(name: "192", host: "10.11.154.192", sshPort: 20064, username: "sunyun", remotePort: 17891)
        profile.connectionMode = .reverseDynamic
        model.saveDraftProfile(profile)
        profile = model.profiles[0]
        var snap = TunnelSnapshot.idle(profile.id)
        snap.phase = .error
        snap.sshProcessRunning = false
        snap.humanReadableDetail = "远端 127.0.0.1:17890 监听失败：端口可能被占用或服务器禁止转发。"
        snap.failureKind = .remoteBindConflict
        spy.onEvent?(.snapshot(snap))
        let reported = await waitSmokeUntil {
            if case .report(let list)? = model.portConflict?.state { return list.count == 2 }
            return false
        }
        check("F14a", "端口冲突自动触发 SSH 诊断并报告占用者", reported)
        let before = spy.connects.count
        model.cleanRemoteResidueAndReconnect()
        let reconnected = await waitSmokeUntil { spy.connects.count == before + 1 }
        check("F14b", "确认清理后自动重连且撤卡", reconnected && model.portConflict == nil)
    }

    @MainActor
    private static func bindConflictChecks() async {
        let spy = FeatureTunnelSpy()
        let runtime = ManagedTunnelService(underlying: spy)
        runtime.retryBaseSeconds = 0.03
        runtime.maximumRetrySeconds = 0.05
        runtime.monitorTickSeconds = 0.02
        runtime.remoteBindConflictWindowSeconds = 0.3

        var profile = ServerProfile(name: "192", host: "10.11.154.192", sshPort: 20064, username: "sunyun", remotePort: 7890)
        profile.reconnectEnabled = true
        runtime.connect(configuration: TunnelConfiguration(profile: profile, localEndpoint: nil))

        func conflictSnapshot() -> TunnelSnapshot {
            var snap = TunnelSnapshot.idle(profile.id)
            snap.phase = .error
            snap.sshProcessRunning = false
            snap.humanReadableDetail = "远端 127.0.0.1:17890 监听失败：端口可能被占用或服务器禁止转发。"
            snap.failureKind = .remoteBindConflict
            return snap
        }
        // 重连结局 = 立即再报冲突（真实协调器在 -R 绑定失败时同样直接退出为 error，不会先报 connected）
        spy.connectOutcome = conflictSnapshot()
        spy.onEvent?(.snapshot(conflictSnapshot()))
        let retried = await waitSmokeUntil { spy.connects.count >= 2 }
        check("F10", "端口冲突（旧 sshd 未释放）窗口内自动重试", retried)

        try? await Task.sleep(nanoseconds: 400_000_000)
        let before = spy.connects.count
        spy.onEvent?(.snapshot(conflictSnapshot()))
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("F11", "窗口过后仍冲突停止自动重试（终态指引）", spy.connects.count == before)
        runtime.terminateAllSessions()

        // F15 本地 Relay 端口冲突：同一限时重试窗口
        let relaySpy = FeatureTunnelSpy()
        let relayRuntime = ManagedTunnelService(underlying: relaySpy)
        relayRuntime.retryBaseSeconds = 0.03
        relayRuntime.maximumRetrySeconds = 0.05
        relayRuntime.monitorTickSeconds = 0.02
        relayRuntime.remoteBindConflictWindowSeconds = 60
        var relayProfile = ServerProfile(name: "relay", host: "10.0.0.7", sshPort: 22, username: "u", remotePort: 7890)
        relayProfile.reconnectEnabled = true
        relayRuntime.connect(configuration: TunnelConfiguration(profile: relayProfile, localEndpoint: nil))
        _ = await waitSmokeUntil { relaySpy.connects.count == 1 }
        var relayError = TunnelSnapshot.idle(relayProfile.id)
        relayError.phase = .error
        relayError.sshProcessRunning = false
        relayError.humanReadableDetail = "本地 Relay 无法启动（端口可能被占用）：地址已被使用"
        relayError.failureKind = .localRelayConflict
        relaySpy.onEvent?(.snapshot(relayError))
        let relayRetried = await waitSmokeUntil { relaySpy.connects.count == 2 }
        check("F15", "本地 Relay 端口冲突限时自动重连", relayRetried)
        relayRuntime.terminateAllSessions()
    }

    @MainActor
    private static func networkRestorationChecks() async {
        let spy = FeatureTunnelSpy()
        let runtime = ManagedTunnelService(underlying: spy)
        runtime.retryBaseSeconds = 0.05
        runtime.maximumRetrySeconds = 0.1
        runtime.monitorTickSeconds = 0.05
        runtime.resolveEndpoint = nil

        var reconnect = ServerProfile(name: "r", host: "10.0.0.1", sshPort: 22, username: "u", remotePort: 7890)
        reconnect.reconnectEnabled = true
        let cfg = TunnelConfiguration(profile: reconnect, localEndpoint: nil)
        runtime.connect(configuration: cfg)
        _ = await waitSmokeUntil { spy.connects.count == 1 && spy.isActive(profileID: reconnect.id) }

        // 活跃 + 允许自动重连 → 系统断开 + 立即重建
        runtime.handleNetworkRestoration()
        let reconnected = await waitSmokeUntil { spy.connects.count == 2 }
        check("F06a", "网络恢复：活跃会话回收并立即重建（绕过 ServerAlive 等待）",
              reconnected && spy.systemReasons.contains("网络已恢复"))

        // 未开自动重连：网络恢复不惊动（保持用户语义）
        var manual = ServerProfile(name: "m", host: "10.0.0.2", sshPort: 22, username: "u", remotePort: 7891)
        manual.reconnectEnabled = false
        let manualSpy = FeatureTunnelSpy()
        let manualRuntime = ManagedTunnelService(underlying: manualSpy)
        manualRuntime.connect(configuration: TunnelConfiguration(profile: manual, localEndpoint: nil))
        _ = await waitSmokeUntil { manualSpy.connects.count == 1 }
        manualRuntime.handleNetworkRestoration()
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("F06b", "未开自动重连的会话不被网络恢复触碰",
              manualSpy.connects.count == 1 && manualSpy.systemReasons.isEmpty)
        runtime.terminateAllSessions()
        manualRuntime.terminateAllSessions()

        // F06c 多 profile 错峰重建：同时活跃时不得同一瞬间全部拉起
        let staggerSpy = FeatureTunnelSpy()
        let staggerRuntime = ManagedTunnelService(underlying: staggerSpy)
        staggerRuntime.retryBaseSeconds = 0.05
        staggerRuntime.monitorTickSeconds = 0.05
        staggerRuntime.networkRestorationStaggerSeconds = 0.15
        staggerRuntime.resolveEndpoint = nil
        var pa = ServerProfile(name: "a", host: "10.0.0.11", sshPort: 22, username: "u", remotePort: 7890)
        pa.reconnectEnabled = true
        var pb = ServerProfile(name: "b", host: "10.0.0.12", sshPort: 22, username: "u", remotePort: 7891)
        pb.reconnectEnabled = true
        staggerRuntime.connect(configuration: TunnelConfiguration(profile: pa, localEndpoint: nil))
        staggerRuntime.connect(configuration: TunnelConfiguration(profile: pb, localEndpoint: nil))
        _ = await waitSmokeUntil { staggerSpy.isActive(profileID: pa.id) && staggerSpy.isActive(profileID: pb.id) }
        let baseline = staggerSpy.connects.count // 初始建立各 1 次
        staggerRuntime.handleNetworkRestoration()
        // 第一个立即重建；第二个在错峰间隔之后——间隔窗口内只应有一个
        try? await Task.sleep(nanoseconds: 60_000_000)
        let midCount = staggerSpy.connects.count - baseline
        let allDone = await waitSmokeUntil { staggerSpy.connects.count - baseline == 2 }
        check("F06c", "网络恢复多 profile 错峰重建（非同时拉起）",
              allDone && midCount == 1)
        staggerRuntime.terminateAllSessions()
    }

    @MainActor
    private static func upgradeChecks() async {
        final class ScriptedDetector: ProxyDetectorService {
            var onStateChange: (@MainActor (ProxyDetectionState) -> Void)?
            func startObservingSystemChanges() -> Bool { true }
            func detect() {}
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBridgeSmokeUp-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let spy = FeatureTunnelSpy()
        let detector = ScriptedDetector()
        let model = AppViewModel(
            profileStore: ProfileRepository(directoryURL: dir),
            settingsStore: AppSettingsStore(directoryURL: dir),
            tunnel: spy, proxyDetector: detector,
            logStore: LogStore(), secrets: InMemoryPasswordStore()
        )
        // 启动装载异步化：以「探针回调已挂接」为 wireServices 完成信号
        _ = await waitSmokeUntil { detector.onStateChange != nil }
        var profile = ServerProfile(name: "自动机", host: "10.0.0.3", sshPort: 22, username: "u", remotePort: 17891)
        profile.connectionMode = .automatic
        profile.reconnectEnabled = false
        model.saveDraftProfile(profile)
        profile = model.profiles[0]

        // 活跃动态会话（自动模式回退产物）：先真实 connect 建立 active，再声明动态模式
        spy.connect(configuration: TunnelConfiguration(profile: profile, localEndpoint: nil))
        var snap = TunnelSnapshot.idle(profile.id)
        snap.phase = .connected
        snap.sshProcessRunning = true
        snap.remoteProbeVerified = true
        snap.effectiveMode = .reverseDynamic
        spy.onEvent?(.snapshot(snap))

        func push(port: Int) {
            var state = ProxyDetectionState()
            state.candidates = [ProxyCandidate(
                endpoint: LocalProxyEndpoint(host: "127.0.0.1", port: port, protocol: .http, origin: .systemHTTP, verifiedAt: Date()),
                capability: .verified
            )]
            detector.onStateChange?(state)
        }
        push(port: 7898) // 第一次：记录，不升级
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("F07a", "仅一次验证不升级（需连续两次防横跳）", spy.connects.count == 1 && spy.systemReasons.isEmpty)
        push(port: 7898) // 第二次：同一端点 → 升级重连
        let upgraded = await waitSmokeUntil { spy.connects.count == 2 }
        check("F07b", "连续两次验证同一端点 → 断开重建切回静态",
              upgraded && spy.systemReasons.contains { $0.contains("静态转发") })
    }

    /// 受控重建（自动修复）与「自动重连」解耦：autoRepairEnabled 单独管「活着但业务坏要不要修」。
    @MainActor
    private static func autoRepairChecks() async {
        func degraded(_ id: UUID, _ count: Int) -> TunnelSnapshot {
            var snap = TunnelSnapshot.idle(id)
            snap.phase = .degraded
            snap.sshProcessRunning = true
            snap.consecutiveRemoteFailures = count
            snap.humanReadableDetail = "远端代理请求失败（curl exit 28）"
            return snap
        }
        func healthy(_ id: UUID) -> TunnelSnapshot {
            var snap = TunnelSnapshot.idle(id)
            snap.phase = .connected
            snap.sshProcessRunning = true
            snap.consecutiveRemoteFailures = 0
            snap.humanReadableDetail = "手动检查完成：远端验证通过（HTTP 401）"
            return snap
        }

        // AR01 自动重连关闭 + 自动修复开启：窗口内三次硬失败仍受控重建
        let spy = FeatureTunnelSpy()
        let runtime = ManagedTunnelService(underlying: spy)
        runtime.businessFailureThreshold = 3
        runtime.businessRecoveryCooldownSeconds = 0.05
        var profile = ServerProfile(name: "ar1", host: "10.0.0.20", sshPort: 22, username: "u", remotePort: 7892)
        profile.reconnectEnabled = false
        profile.autoRepairEnabled = true
        runtime.connect(configuration: TunnelConfiguration(profile: profile, localEndpoint: nil))
        _ = await waitSmokeUntil { spy.connects.count == 1 }
        spy.onEvent?(.snapshot(healthy(profile.id)))
        spy.onEvent?(.snapshot(degraded(profile.id, 1)))
        spy.onEvent?(.snapshot(degraded(profile.id, 2)))
        spy.onEvent?(.snapshot(degraded(profile.id, 3)))
        let rebuilt = await waitSmokeUntil { spy.connects.count == 2 && spy.systemReasons.count == 1 }
        check("AR01", "自动重连关闭不抑制受控重建（autoRepairEnabled 独立生效）", rebuilt)
        runtime.terminateAllSessions()

        // AR02 自动修复关闭：阈值凑齐也不重建
        let offSpy = FeatureTunnelSpy()
        let offRuntime = ManagedTunnelService(underlying: offSpy)
        offRuntime.businessFailureThreshold = 3
        offRuntime.businessRecoveryCooldownSeconds = 0.05
        var offProfile = ServerProfile(name: "ar2", host: "10.0.0.21", sshPort: 22, username: "u", remotePort: 7892)
        offProfile.autoRepairEnabled = false
        offRuntime.connect(configuration: TunnelConfiguration(profile: offProfile, localEndpoint: nil))
        _ = await waitSmokeUntil { offSpy.connects.count == 1 }
        offSpy.onEvent?(.snapshot(healthy(offProfile.id)))
        offSpy.onEvent?(.snapshot(degraded(offProfile.id, 1)))
        offSpy.onEvent?(.snapshot(degraded(offProfile.id, 2)))
        offSpy.onEvent?(.snapshot(degraded(offProfile.id, 3)))
        try? await Task.sleep(nanoseconds: 200_000_000)
        check("AR02", "自动修复关闭时不重建（保持 degraded 探测）",
              offSpy.connects.count == 1 && offSpy.systemReasons.count == 0)
        offRuntime.terminateAllSessions()

        // AR03 连接中途关闭自动重连：已排程的受控重建不被误杀
        let midSpy = FeatureTunnelSpy()
        let midRuntime = ManagedTunnelService(underlying: midSpy)
        midRuntime.businessFailureThreshold = 3
        midRuntime.businessRecoveryCooldownSeconds = 0.3
        var midProfile = ServerProfile(name: "ar3", host: "10.0.0.22", sshPort: 22, username: "u", remotePort: 7892)
        midProfile.reconnectEnabled = true
        midProfile.autoRepairEnabled = true
        midRuntime.connect(configuration: TunnelConfiguration(profile: midProfile, localEndpoint: nil))
        _ = await waitSmokeUntil { midSpy.connects.count == 1 }
        midSpy.onEvent?(.snapshot(healthy(midProfile.id)))
        midSpy.onEvent?(.snapshot(degraded(midProfile.id, 1)))
        midSpy.onEvent?(.snapshot(degraded(midProfile.id, 2)))
        midSpy.onEvent?(.snapshot(degraded(midProfile.id, 3)))
        midRuntime.updateReconnectPreference(profileID: midProfile.id, enabled: false, rememberPassword: false)
        let midRebuilt = await waitSmokeUntil { midSpy.connects.count == 2 && midSpy.systemReasons.count == 1 }
        check("AR03", "关闭自动重连不取消进行中的受控重建", midRebuilt)
        midRuntime.terminateAllSessions()

        // PH 进程句柄退出收尾：死锁防护 + 末段数据保全 + 资源释放
        await processHandleChecks()
    }

    /// 等待磁盘日志文件出现指定子串（写盘异步化后的同步点）。
    static func waitSmokeUntilFile(_ url: URL, contains substring: String, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.contains(substring) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    /// 真实进程验证 FoundationSSHProcessHandle 的退出收尾：
    /// - 正常退出：末段 stderr 完整保留（分类关键特征不丢）；
    /// - 派生子进程持有写端（EOF 永不到达）：onExit 仍在限时内派发，
    ///   且 isRunning/exitCode/stderrTail 查询不被阻塞（旧实现持锁
    ///   readDataToEndOfFile 会死锁主线程上全部查询）；
    /// - closeResources 幂等，关闭后仍可读取已缓冲的 tail。
    @MainActor
    static func processHandleChecks() async {
        // PH01 正常退出：末段 stderr 不丢
        let normal = FoundationSSHProcessHandle(
            arguments: ["-c", "echo tail-line >&2; exit 3"],
            environment: ["PATH": "/bin"],
            executableURL: URL(fileURLWithPath: "/bin/sh")
        )
        let normalExit = ExitBox()
        normal.onExit = { code in normalExit.record(code) }
        try? normal.start()
        let normalDone = await waitSmokeUntil { normalExit.value != nil }
        try? await Task.sleep(nanoseconds: 100_000_000) // 等排空线程完全落定，避免跨用例干扰
        check("PH01", "正常退出：onExit 派发且末段 stderr 保留",
              normalDone && normalExit.value == 3 && normal.stderrTail.contains("tail-line"))
        normal.closeResources()
        normal.closeResources() // 幂等：二次调用不崩溃
        check("PH01b", "closeResources 幂等且已缓冲 tail 仍可读",
              normal.stderrTail.contains("tail-line"))

        // PH02 残留子进程持有写端：EOF 永不到达，退出收尾必须限时返回，
        // 查询接口不得被阻塞（旧实现：持锁 readDataToEndOfFile → 死锁）。
        // 构造残留：后台子进程只继承 stderr 写端（stdout/stdin 指向
        // /dev/null），主 shell 退出后写端仍被持有，EOF 永不到达。
        let stranded = FoundationSSHProcessHandle(
            arguments: ["-c", "echo early >&2; sleep 3 >/dev/null & exit 0"],
            environment: ["PATH": "/bin"],
            executableURL: URL(fileURLWithPath: "/bin/sh")
        )
        let strandedExit = ExitBox()
        stranded.onExit = { code in strandedExit.record(code) }
        try? stranded.start()
        // 给排空留出时间：残留写端在场时，收尾必须在 ≈1 秒超时内返回
        // 并派发 onExit（旧实现在此无限阻塞，onExit 永不派发）
        let strandedExited = await waitSmokeUntil(timeout: 1.5) { strandedExit.value != nil }
        // 退出后查询必须立即可用（不被排空阻塞）
        let queryFresh = stranded.isRunning == false
            && stranded.exitCode != nil
            && stranded.stderrTail.contains("early")
        check("PH02", "残留写端子进程：onExit 限时派发且查询不阻塞（无死锁）",
              strandedExited && queryFresh)
        stranded.closeResources()
        // 后台 sleep 自行到期，若主进程仍未退出则清理主进程
        if stranded.isRunning { stranded.forceTerminate() }
    }
}

/// 跨隔离域记录退出码的最小容器（冒烟测试内部用；onExit 在任意线程触发）。
final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32?
    var value: Int32? { lock.lock(); defer { lock.unlock() }; return stored }
    func record(_ code: Int32) { lock.lock(); stored = code; lock.unlock() }
}
