import Foundation
import Darwin

/// 一个可等待退出的 SSH 进程句柄抽象（测试注入 fake / 生产 Foundation.Process）。
/// Sendable：句柄需跨隔离域（ detached Task 中 SIGKILL 升级）使用；实现均为锁保护/不可变。
protocol SSHProcessHandle: AnyObject, Sendable {
    /// 进程退出回调（任意线程触发；实现方保证只回调一次）。
    var onExit: (@Sendable (Int32) -> Void)? { get set }
    func start() throws
    /// 优雅终止（SIGTERM）。
    func terminate()
    /// 强制终止（SIGKILL）。
    func forceTerminate()
    var isRunning: Bool { get }
    /// nil = 仍在运行。
    var exitCode: Int32? { get }
    /// 最近 stderr（尾部截断，线程安全快照）。
    var stderrTail: String { get }
    /// 最近 stdout（远端探测用；-N 隧道通常为空）。
    var stdoutTail: String { get }
    /// 显式释放底层资源（管道 fd 等）；幂等，退出后调用无害。
    /// 由句柄在退出收尾/终止路径自行调用，调用方无需感知。
    func closeResources()
}

/// 进程工厂抽象。
protocol SSHProcessFactory: AnyObject, Sendable {
    func make(arguments: [String], environment: [String: String]) -> SSHProcessHandle
}

/// 生产实现：直启 `/usr/bin/ssh`（参数数组，不经 shell）。
final class FoundationSSHProcessFactory: SSHProcessFactory {
    init() {}

    func make(arguments: [String], environment: [String: String]) -> SSHProcessHandle {
        FoundationSSHProcessHandle(arguments: arguments, environment: environment)
    }
}

/// ssh 子进程环境：只透传认证与解析所需变量，杜绝其他继承。
/// - HOME：known_hosts / ~/.ssh/config 定位
/// - SSH_AUTH_SOCK：ssh-agent 认证（缺失时 agent 模式认证失败并分类提示）
/// - PATH：ssh 自身解析辅助程序
/// - 密码模式追加 SSH_ASKPASS 三件套（见 SSHAskpassCredential）：
///   密码经 helper 读凭据文件交付，不经 argv / 环境变量 / 日志。
enum SSHProcessLauncher {
    static func sshEnvironment(credential: SSHAskpassCredential? = nil) -> [String: String] {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
        ]
        if let sock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
            env["SSH_AUTH_SOCK"] = sock
        }
        if let credential, credential.isValid {
            for (key, value) in credential.environmentAdditions {
                env[key] = value
            }
        }
        return env
    }
}

/// Foundation.Process 句柄。线程安全：状态经 NSLock 保护，退出回调只发一次。
/// stdin 立即 EOF：-N 隧道与一次性命令都不需要 stdin，杜绝任何交互挂起
/// （密码由 SSH_ASKPASS helper 提供，主机密钥校验强制 yes，均无交互路径）。
final class FoundationSSHProcessHandle: SSHProcessHandle, @unchecked Sendable {
    var onExit: (@Sendable (Int32) -> Void)?

    private let process = Process()
    private let lock = NSLock()
    private var stderrData = Data()
    private var stdoutData = Data()
    private var fired = false
    private var resourcesClosed = false
    private let stderrLimit = 16 * 1024
    private let stdoutLimit = 8 * 1024
    private let stderrPipe = Pipe()
    private let stdoutPipe = Pipe()

    init(
        arguments: [String],
        environment: [String: String],
        executableURL: URL = SSHCommandBuilder.executableURL
    ) {
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        let stdin = Pipe()
        stdin.fileHandleForWriting.closeFile()
        process.standardInput = stdin
        process.standardError = stderrPipe
        process.standardOutput = stdoutPipe
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process.isRunning
    }

    var exitCode: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return process.isRunning ? nil : process.terminationStatus
    }

    var stderrTail: String {
        tail(of: \.stderrData, limit: stderrLimit)
    }

    var stdoutTail: String {
        tail(of: \.stdoutData, limit: stdoutLimit)
    }

    private func tail(of keyPath: ReferenceWritableKeyPath<FoundationSSHProcessHandle, Data>, limit: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        let data = self[keyPath: keyPath]
        let limited = data.count > limit ? data.suffix(limit) : data
        return String(decoding: limited, as: UTF8.self)
    }

    func start() throws {
        // 可读回调与退出收尾共用同一把锁：终止时的收尾读取与在途
        // availableData 并发读同一 FileHandle 既不线程安全，也会让最后一段
        // stderr（恰是分类关键特征）在 onExit 派发后才到达而丢失。
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.appendLocked(data, to: \.stderrData)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.appendLocked(data, to: \.stdoutData)
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            // 收尾必须在锁外：ssh 可能派生继承管道写端的子进程（ProxyCommand、
            // ControlMaster、远端命令 fork 残留），EOF 永不到达时收尾读取会
            // 阻塞——持锁执行会让主线程上所有 isRunning/exitCode/stderrTail
            // 查询（协调器宽限循环每 100ms 一次）全部卡死。
            // 末段 stderr 的保全由「关写端 + 限时排空」保证（见
            // drainPipelinesAfterExit）；即便排空被残留子进程拖满超时，
            // onExit 照常派发（已缓冲数据完整），错误分类不受影响。
            self.drainPipelinesAfterExit()
            let code = process.terminationStatus
            if self.markExited() {
                self.onExit?(code)
            }
            // 退出即释放管道 fd：不等对象释放兜底——ssh 派生的残留子进程
            // 可能长期持有写端，延迟释放会让 fd 随会话次数累积。
            // 缓冲数据已在排空中保全，关闭读端不影响 stderrTail/stdoutTail。
            self.closeResources()
        }
        try process.run()
    }

    /// 进程退出后的管道收尾（锁外执行）：
    /// 1. 停掉异步读取并关闭本端写端副本（若没有残留子进程持有写端，
    ///    EOF 立即到达，排空一步完成）；
    /// 2. 限时排空：用 poll 判定可读性后再 availableData（availableData
    ///    在残留写端存在且无新数据时会阻塞至有新数据，绝不能直接调）；
    ///    全程不持锁等待，markExited/onExit 不被排空阻塞。
    /// 末段 stderr 的保全靠「关写端 + EOF 排空」：正常 ssh 退出路径数据完整；
    /// 异常残留只损失末段，不损失可用性（onExit 照常派发）。
    private func drainPipelinesAfterExit() {
        lock.lock()
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForWriting.closeFile()
        stdoutPipe.fileHandleForWriting.closeFile()
        lock.unlock()
        drainWithTimeout(stderrPipe.fileHandleForReading, into: \.stderrData)
        drainWithTimeout(stdoutPipe.fileHandleForReading, into: \.stdoutData)
    }

    /// 限时排空：poll 判定可读性（≤50ms）→ 可读才 availableData（此时
    /// 必有数据，不阻塞）→ 追加；EOF（poll 返回 POLLHUP/POLLERR 或
    /// availableData 空）即结束；总时长超过 1 秒放弃。残留写端在场时
    /// 最多损失末段数据，onExit 与查询接口不受影响。
    private func drainWithTimeout(_ handle: FileHandle, into keyPath: ReferenceWritableKeyPath<FoundationSSHProcessHandle, Data>) {
        let deadline = DispatchTime.now() + 1.0
        while DispatchTime.now() < deadline {
            var pollResult = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let pollOK = withUnsafeMutablePointer(to: &pollResult) { ptr in
                ptr.withMemoryRebound(to: pollfd.self, capacity: 1) { poll($0, 1, 0) }
            }
            guard pollOK == 0 else { break } // poll 失败：放弃排空
            if (pollResult.revents & Int16(POLLIN)) != 0 {
                lock.lock()
                let data = handle.availableData // 已判定可读：不阻塞
                appendLocked(data, to: keyPath)
                lock.unlock()
                if data.isEmpty { break } // EOF
            } else if (pollResult.revents & (Int16(POLLHUP) | Int16(POLLERR))) != 0 {
                break // 写端全部关闭且无数据：EOF
            } else {
                usleep(20_000) // 20ms 后再探
            }
        }
    }

    /// 显式释放管道资源（幂等）。协调器在会话终态路径调用，
    /// 不依赖对象释放兜底；closeFile 对已关闭句柄无害。
    func closeResources() {
        lock.lock()
        guard !resourcesClosed else { lock.unlock(); return }
        resourcesClosed = true
        lock.unlock()
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.closeFile()
        stdoutPipe.fileHandleForReading.closeFile()
        stderrPipe.fileHandleForWriting.closeFile()
        stdoutPipe.fileHandleForWriting.closeFile()
    }

    /// 调用方已持有 lock。
    private func appendLocked(_ data: Data, to keyPath: ReferenceWritableKeyPath<FoundationSSHProcessHandle, Data>) {
        var buffer = self[keyPath: keyPath]
        buffer.append(data)
        let limit = keyPath == \.stderrData ? stderrLimit : stdoutLimit
        self[keyPath: keyPath] = Data(buffer.suffix(limit))
    }

    private func markExited() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }

    func terminate() {
        lock.lock()
        let running = process.isRunning
        lock.unlock()
        if running { process.terminate() } // SIGTERM
    }

    func forceTerminate() {
        lock.lock()
        let pid = process.processIdentifier
        let running = process.isRunning
        lock.unlock()
        if running && pid > 0 {
            kill(pid, SIGKILL) // 仅作用于本 App 拥有的这一个 PID
        }
    }
}
