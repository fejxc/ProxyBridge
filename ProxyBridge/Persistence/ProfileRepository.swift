import Foundation
import CryptoKit

/// profiles.json 的文档结构。`schemaVersion` 为将来迁移预留：当前仅支持 v1，
/// 高于当前版本的文件留在原处并拒绝覆盖，避免旧版本 App
/// 误读新格式静默丢字段。
struct ProfilesDocument: Codable, Equatable {
    var schemaVersion: Int
    var profiles: [ServerProfile]
    var currentProfileId: UUID?
    /// 默认服务器（启动时选中）；nil = 恢复上次使用的服务器。可选字段向后兼容旧文件。
    var defaultProfileId: UUID? = nil

    static let currentSchemaVersion = 1

    static func empty() -> ProfilesDocument {
        ProfilesDocument(schemaVersion: currentSchemaVersion, profiles: [], currentProfileId: nil)
    }
}

enum ProfileRepositoryError: Error, Equatable {
    /// 文件存在但无法解码。调用方应把原文件挪走保底，再以空文档启动。
    case corrupted(underlying: String)
    case unsupportedVersion(Int)
}

/// Profile 的 JSON 持久化。目录可注入以便测试（U18）。
final class ProfileRepository: @unchecked Sendable {
    private let directoryURL: URL
    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "dev.sunyun.ProxyBridge.profiles")
    /// 最近一次 load() 中被逐条隔离的损坏条目数（0 = 无）；
    /// 供 ProfileManager 如实告知用户「部分条目已隔离」。
    private var lastCorruptedEntryCount = 0
    private var protectOriginal = false
    var originalIsProtected: Bool { queue.sync { protectOriginal } }

    init(directoryURL: URL? = nil) {
        let dir = directoryURL ?? Self.defaultDirectory()
        self.directoryURL = dir
        self.fileURL = dir.appendingPathComponent("profiles.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ProxyBridge", isDirectory: true)
    }

    var storageFileURL: URL { fileURL }

    /// 最近一次 load() 中被隔离的损坏条目数。
    var lastLoadCorruptedEntryCount: Int { queue.sync { lastCorruptedEntryCount } }

    /// 读取。文件不存在 → 空文档；整体解码失败 → 抛 corrupted（不静默丢弃用户数据）；
    /// 个别条目损坏 → 该条目隔离至 corrupt-profiles.json，其余照常加载
    /// （单条损坏不再拖走全部服务器）。
    func load() throws -> ProfilesDocument {
        try queue.sync {
            lastCorruptedEntryCount = 0
            protectOriginal = false
            guard fileManager.fileExists(atPath: fileURL.path) else {
                return .empty()
            }
            protectOriginal = true
            let data = try Data(contentsOf: fileURL)
            // 版本门：高于当前版本的文件不写入，原文件保留给新版本
            if let version = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let schema = version["schemaVersion"] as? Int, schema > ProfilesDocument.currentSchemaVersion {
                throw ProfileRepositoryError.unsupportedVersion(schema)
            }
            do {
                let doc = try decoder.decode(ProfilesDocument.self, from: data)
                // 去重防御：id 重复时保留首次出现
                var seen = Set<UUID>()
                let deduped = doc.profiles.filter { seen.insert($0.id).inserted }
                var out = doc
                out.profiles = deduped
                if let cur = doc.currentProfileId, !seen.contains(cur) {
                    out.currentProfileId = deduped.first?.id
                }
                protectOriginal = false
                return out
            } catch let decodingError as DecodingError {
                // 逐条容错：顶层结构完好但个别条目损坏时，只隔离坏条目，
                // 其余服务器照常加载（旧行为整文件判废 → 用户全部服务器“消失”）
                if let partial = decodePartially(from: data) {
                    return partial
                }
                throw ProfileRepositoryError.corrupted(underlying: String(describing: decodingError))
            } catch {
                throw ProfileRepositoryError.corrupted(underlying: error.localizedDescription)
            }
        }
    }

    /// 逐条容错解码：顶层解不出 profiles 数组 → nil（整体损坏）；
    /// 逐条解码，坏条目收集后写入 corrupt-profiles.json 供人工恢复，
    /// 好条目照常返回。currentProfileId 悬空时回退首个好条目（与全量路径一致）。
    /// 注意：必须在调用方持有的 queue 上执行（quarantineCorruptEntries 无锁）。
    private func decodePartially(from data: Data) -> ProfilesDocument? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawProfiles = root["profiles"] as? [Any] else { return nil }
        let version = root["schemaVersion"] as? Int ?? ProfilesDocument.currentSchemaVersion
        var good: [ServerProfile] = []
        var bad: [Any] = []
        var seen = Set<UUID>()
        for raw in rawProfiles {
            guard let entry = raw as? [String: Any] else { bad.append(raw); continue }
            do {
                let profile = try decoder.decode(ServerProfile.self, from: try JSONSerialization.data(withJSONObject: entry))
                guard seen.insert(profile.id).inserted else { continue } // 重复 id：保留首个
                good.append(profile)
            } catch {
                bad.append(raw)
            }
        }
        lastCorruptedEntryCount = bad.count
        protectOriginal = !bad.isEmpty && !quarantineCorruptEntries(bad)
        var out = ProfilesDocument(schemaVersion: version, profiles: good, currentProfileId: nil)
        if let cur = root["currentProfileId"] as? String, let id = UUID(uuidString: cur), seen.contains(id) {
            out.currentProfileId = id
        } else {
            out.currentProfileId = good.first?.id
        }
        if let def = root["defaultProfileId"] as? String, let id = UUID(uuidString: def), seen.contains(id) {
            out.defaultProfileId = id
        }
        return out
    }

    /// 同一批损坏条目只备份一次。无法保全原始数据时仍展示可读条目，但暂停覆盖原文件。
    private func quarantineCorruptEntries(_ entries: [Any]) -> Bool {
        do {
            let data = try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys])
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let side = directoryURL.appendingPathComponent("corrupt-profiles-\(digest).json")
            if fileManager.fileExists(atPath: side.path) { return try Data(contentsOf: side) == data }
            try data.write(to: side, options: .withoutOverwriting)
            return true
        } catch { return false }
    }

    /// 原子写入。目录不存在时自动创建。
    func save(_ document: ProfilesDocument) throws {
        try queue.sync {
            if protectOriginal && fileManager.fileExists(atPath: fileURL.path) {
                throw NSError(domain: "ProxyBridge.Profiles", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "无法安全覆盖 profiles.json，请先备份原文件并检查版本与文件权限。"
                ])
            }
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let data = try encoder.encode(document)
            try data.write(to: fileURL, options: [.atomic])
            protectOriginal = false
        }
    }

    /// 将无法解码的文件改名保底（附时间戳 + 随机后缀防同秒碰撞），返回新路径。失败时抛底层错误。
    @discardableResult
    func quarantineCorruptFile() throws -> URL {
        try queue.sync {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let side = fileURL.deletingLastPathComponent()
                .appendingPathComponent("profiles.corrupt-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            try fileManager.moveItem(at: fileURL, to: side)
            protectOriginal = false
            return side
        }
    }
}
