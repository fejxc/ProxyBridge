import Foundation
import Observation

@MainActor
@Observable
final class HostKeyPromptCoordinator {
    enum ScanState: Equatable {
        case idle
        case scanning
        case fetched([HostKeyRecord])
        case failed(String)
    }
    private(set) var pendingID: UUID?
    private(set) var state: ScanState = .idle
    private var target: (host: String, port: Int)?
    private var scanTask: Task<Void, Never>?
    private let hostKeyTrust: (any HostKeyTrustProviding)?
    private let logStore: LogStore

    init(service: (any HostKeyTrustProviding)?, logStore: LogStore) {
        self.hostKeyTrust = service
        self.logStore = logStore
    }

    func observe(_ snapshot: TunnelSnapshot) {
        if snapshot.hostKeyNeedsTrust {
            if pendingID == nil { pendingID = snapshot.profileId }
        } else if snapshot.phase != .authRequired {
            clear(snapshot.profileId)
        }
    }

    func clear(_ id: UUID) {
        guard pendingID == id else { return }
        scanTask?.cancel()
        scanTask = nil
        target = nil
        pendingID = nil
        state = .idle
    }

    func scan(_ profile: ServerProfile) {
        let id = profile.id
        guard pendingID == id else { return }
        guard let hostKeyTrust else {
            state = .failed("当前构建未装配指纹扫描服务")
            return
        }
        scanTask?.cancel()
        target = (profile.host, profile.sshPort)
        state = .scanning
        logStore.append(raw: "正在获取「\(profile.name)」的主机指纹（ssh-keyscan \(profile.host):\(profile.sshPort)）", level: .info, profileId: id)
        scanTask = Task { @MainActor [weak self, hostKeyTrust] in
            let records = await hostKeyTrust.scan(host: profile.host, port: profile.sshPort)
            guard !Task.isCancelled, let self, self.pendingID == id else { return }
            if records.isEmpty {
                self.state = .failed("未获取到主机公钥：网络不可达、SSH 端口未开放或主机名错误")
                self.logStore.append(raw: "主机指纹获取失败（无返回）", level: .error, profileId: id)
            } else {
                self.state = .fetched(records)
            }
        }
    }

    /// 用户确认指纹无误：写入 known_hosts 并自动重连。
    func confirm(_ profile: ServerProfile) -> Bool {
        let id = profile.id
        guard pendingID == id, case .fetched(let records) = state else { return false }
        guard target?.host == profile.host, target?.port == profile.sshPort else {
            state = .failed("服务器地址或端口已更改，请重新获取指纹")
            return false
        }
        guard hostKeyTrust?.trust(records) == true else {
            state = .failed("写入 known_hosts 失败：请检查 ~/.ssh 目录与文件权限")
            return false
        }
        logStore.append(
            raw: "已信任「\(profile.name)」的主机指纹（写入 \(records.count) 条公钥），自动重连",
            level: .success, profileId: id
        )
        clear(id)
        return true
    }

    /// 用户放弃：保持 authRequired 终态（不自动重试，语义与取消密码输入一致）。
    func dismiss() {
        guard let id = pendingID else { return }
        logStore.append(raw: "已跳过主机指纹确认；可稍后在终端 ssh 一次或重新连接再试", level: .info, profileId: id)
        clear(id)
    }
}
