import Foundation

/// 按服务器合并异常通知。取消时同步移除登记，旧任务不能覆盖新的定时器或冷却时间。
@MainActor
final class ConnectionNotificationScheduler {
    private struct Pending {
        let generation: UUID
        let task: Task<Void, Never>
    }

    private var pending: [UUID: Pending] = [:]
    private var policy = ConnectionNotificationPolicy()
    private let services: (any AppSystemIntegrating)?
    private let logStore: LogStore

    init(services: (any AppSystemIntegrating)?, logStore: LogStore) {
        self.services = services
        self.logStore = logStore
    }

    func reset(_ id: UUID) {
        pending.removeValue(forKey: id)?.task.cancel()
        policy.reset(profileID: id)
    }

    func cancelAll() {
        for item in pending.values { item.task.cancel() }
        pending.removeAll()
    }

    func consider(_ snapshot: TunnelSnapshot, enabled: Bool, delay: Double,
                  currentPhase: @escaping @MainActor () -> TunnelPhase?) {
        let id = snapshot.profileId
        switch snapshot.phase {
        case .idle:
            reset(id)
            return
        case .connected, .error, .authRequired:
            pending.removeValue(forKey: id)?.task.cancel()
        default: break
        }
        guard enabled, let services, pending[id] == nil,
              let message = ConnectionNotificationPolicy.message(for: snapshot.phase),
              !snapshot.humanReadableDetail.contains("自动重连已关闭") else { return }
        let generation = UUID()
        let task = Task { @MainActor [weak self] in
            if snapshot.phase == .degraded {
                do { try await Task.sleep(for: .seconds(max(0, delay))) }
                catch { return }
            }
            guard let self, self.pending[id]?.generation == generation else { return }
            defer {
                if self.pending[id]?.generation == generation { self.pending[id] = nil }
            }
            guard !Task.isCancelled, let phase = currentPhase(), phase != .idle, phase != .connected,
                  snapshot.phase != .degraded || phase == .degraded,
                  self.policy.shouldSend(profileID: id, now: Date()) else { return }
            do {
                try await services.postNotification(profileID: id, body: message)
                guard self.pending[id]?.generation == generation else { return }
                self.policy.markSent(profileID: id, now: Date())
            } catch {
                self.logStore.append(raw: "发送连接异常通知失败：\(error.localizedDescription)", level: .warning, profileId: id)
            }
        }
        pending[id] = Pending(generation: generation, task: task)
    }
}
