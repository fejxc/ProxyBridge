import Foundation
import Darwin

/// 一个可等待退出的 SSH 进程句柄抽象（测试注入 fake / 生产直启 ssh）。
/// Sendable：句柄需跨隔离域（ detached Task 中 SIGKILL 升级）使用；实现须同步访问状态。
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

/// 保留原句柄接口。直接启动和回收子进程，避免 Foundation.Process 在取得
/// audit token 之前异步回收 PID。状态、非阻塞读取及关闭都在同一串行队列。
final class FoundationSSHProcessHandle: SSHProcessHandle, @unchecked Sendable {
    private let queue = DispatchQueue(label: "ProxyBridge.ssh.process")
    private let executableURL: URL
    private let arguments: [String]
    private let environment: [String: String]
    private var callback: (@Sendable (Int32) -> Void)?
    private var exitSource: DispatchSourceProcess?
    private var token: audit_token_t?
    private var status: Int32?
    private let stderr = Output(limit: 16 * 1024)
    private let stdout = Output(limit: 8 * 1024)

    init(
        arguments: [String],
        environment: [String: String],
        executableURL: URL = SSHCommandBuilder.executableURL
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
    }

    var onExit: (@Sendable (Int32) -> Void)? {
        get { queue.sync { callback } }
        set { queue.sync { callback = newValue } }
    }

    var isRunning: Bool { queue.sync { exitSource != nil } }
    var exitCode: Int32? { queue.sync { status } }
    var stderrTail: String { queue.sync { stderr.tail } }
    var stdoutTail: String { queue.sync { stdout.tail } }

    func start() throws {
        try queue.sync {
            guard exitSource == nil, status == nil else { throw POSIXError(.EALREADY) }
            let out = Pipe(), err = Pipe()
            defer {
                out.fileHandleForWriting.closeFile()
                err.fileHandleForWriting.closeFile()
            }
            try Self.nonblocking(out.fileHandleForReading)
            try Self.nonblocking(err.fileHandleForReading)
            let pid = try spawn(stdout: out.fileHandleForWriting.fileDescriptor,
                                stderr: err.fileHandleForWriting.fileDescriptor)
            stdout.watch(out.fileHandleForReading, on: queue)
            stderr.watch(err.fileHandleForReading, on: queue)
            // 即便协调器已放掉句柄，也要保活到退出收尾（含延迟 SIGKILL）。
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            exitSource = source
            source.setEventHandler { self.reap(pid) }
            source.activate()
        }
    }

    /// 本应用不使用全局 wait(-1)。正常 SIGCHLD 语义下，waitid 回收前子进程
    /// 即使已退出，其 PID 也不会复用。若系统配置了自动回收，则不启动。
    private func spawn(stdout: Int32, stderr: Int32) throws -> pid_t {
        var disposition = sigaction()
        guard sigaction(SIGCHLD, nil, &disposition) == 0,
              disposition.__sigaction_u.__sa_handler == nil,
              disposition.sa_flags & SA_NOCLDWAIT == 0 else { throw POSIXError(.ECHILD) }

        func check(_ result: Int32) throws {
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))
        // -N 与一次性命令都不与 stdin 交互，密码走 SSH_ASKPASS。
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var mask = sigset_t()
        try check(posix_spawnattr_setsigmask(&attributes, &mask))

        let path = executableURL.path
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for ptr in argv { free(ptr) }
            for ptr in envp { free(ptr) }
        }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { throw POSIXError(.ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, path, &actions, &attributes, argv, envp))
        return pid
    }

    private static func auditToken(for pid: pid_t) -> audit_token_t? {
        let ownTask = task_self_trap()
        defer { mach_port_deallocate(ownTask, ownTask) }
        var task = mach_port_name_t()
        guard task_name_for_pid(ownTask, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(ownTask, task) }
        var token = audit_token_t()
        let capacity = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS && count == capacity ? token : nil
    }

    func terminate() { send(SIGTERM) }
    func forceTerminate() { send(SIGKILL) }

    /// NOTE_EXIT 只通知退出。与唯一的回收者串行，首次发信号时绑定仍由本句柄
    /// 持有的子进程（允许启动脚本先 exec）。升级必须复用同一 token，由内核
    /// 在发送时校验 PID 版本。无令牌、exec 换代或拒绝时绝不退回 kill(pid)。
    private func send(_ signal: Int32) {
        queue.sync {
            guard let source = exitSource else { return }
            let pid = pid_t(source.handle)
            var info = siginfo_t()
            guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
                  info.si_pid == 0 else { return }
            if token == nil { token = Self.auditToken(for: pid) }
            guard var identity = token else { return }
            _ = proc_signal_with_audittoken(&identity, signal)
        }
    }

    private func reap(_ pid: pid_t) {
        guard exitSource != nil else { return }
        token = nil
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG)
        if (result < 0 && errno == EINTR) || (result == 0 && info.si_pid == 0) {
            // NOTE_EXIT 有可能先于可回收状态到达，不阻塞队列或主线程查询。
            queue.asyncAfter(deadline: .now() + .milliseconds(10)) { self.reap(pid) }
            return
        }
        stderr.finish()
        stdout.finish()
        // SSHRemoteProbe 等直接轮询 isRunning，必须在两路末段可见后再公布退出。
        let code = result == 0 ? info.si_status : 255
        status = code
        exitSource?.cancel()
        exitSource = nil
        if let notify = callback {
            callback = nil
            DispatchQueue.global().async { notify(code) } // 允许回调重入查询和关闭
        }
    }

    func closeResources() {
        queue.sync {
            stderr.finish()
            stdout.finish()
        }
    }

    private static func nonblocking(_ handle: FileHandle) throws {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// 每路只有一个读取者。取消处理器独占 close，杜绝在途读取命中复用的 fd。
    private final class Output {
        private let limit: Int
        private var data = Data()
        private var source: DispatchSourceRead?
        var tail: String { String(decoding: data, as: UTF8.self) }

        init(limit: Int) { self.limit = limit }

        func watch(_ handle: FileHandle, on queue: DispatchQueue) {
            let reader = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
            source = reader
            reader.setEventHandler { [weak self] in self?.drain() }
            reader.setCancelHandler { handle.closeFile() }
            reader.activate()
        }

        func finish() {
            drain()
            source?.cancel()
            source = nil
        }

        // O_NONBLOCK 直接取代 poll + availableData，HUP 时也先读完已有字节。
        // EOF 或 EAGAIN 即停，无需等残留子进程关闭写端。每轮上限 256 KiB
        // 超过 macOS 管道容量，也避免连续输出的后代饿死另一管道或退出回调。
        private func drain() {
            guard let source else { return }
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            for _ in 0..<16 {
                let n = buffer.withUnsafeMutableBytes { read(Int32(source.handle), $0.baseAddress, $0.count) }
                if n > 0 {
                    data.append(contentsOf: buffer.prefix(n))
                    if data.count > limit { data = Data(data.suffix(limit)) }
                } else if n == -1 && errno == EINTR {
                    continue
                } else {
                    if n == 0 || errno != EAGAIN {
                        source.cancel()
                        self.source = nil
                    }
                    return
                }
            }
        }
    }
}
