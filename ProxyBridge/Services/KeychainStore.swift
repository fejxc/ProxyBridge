import Foundation
import Security
import OSLog

/// SSH 密码的安全存储抽象。
/// 生产实现为 macOS Keychain（kSecClassGenericPassword，按 profile UUID 隔离）；
/// 测试/冒烟注入内存实现。密码绝不明文进入 profiles.json 或日志。
protocol PasswordStoring: AnyObject, Sendable {
    /// 返回是否写入成功（调用方可据此如实呈现；不抛错，避免把钥匙串状态
    /// 泄露进异常路径）。
    @discardableResult
    func save(_ password: String, for profileID: UUID) -> Bool
    func load(for profileID: UUID) -> String?
    func delete(for profileID: UUID)
    func exists(for profileID: UUID) -> Bool
}

/// 生产实现：Keychain。
/// 可访问性 `AfterFirstUnlock`：用户登录后本会话 App 均可读写（本应用为用户会话菜单栏应用）。
final class KeychainPasswordStore: PasswordStoring, @unchecked Sendable {
    private let service: String

    /// SSH 密码与上游代理密码用不同 service 隔离（同 account 互不可见）。
    init(service: String = "dev.sunyun.ProxyBridge.ssh-password") {
        self.service = service
    }

    private func baseQuery(for profileID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
        ]
    }

    @discardableResult
    func save(_ password: String, for profileID: UUID) -> Bool {
        save(password, for: profileID, update: SecItemUpdate, add: { SecItemAdd($0, nil) })
    }

    /// 分开匹配条件与更新值，测试可注入 Security 调用以验证更新和新增的边界。
    func save(_ password: String, for profileID: UUID,
              update: (CFDictionary, CFDictionary) -> OSStatus,
              add: (CFDictionary) -> OSStatus) -> Bool {
        let query = baseQuery(for: profileID)
        let data = Data(password.utf8)
        // upsert：先更新，仅当记录不存在时才新增。
        // 绝不用「先删后加」：Delete 成功而 Add 失败（钥匙串锁定、磁盘满等）
        // 会把已存密码永久删除，用户「记住的密码」静默丢失。
        let attributes = [kSecValueData as String: data] as CFDictionary
        let updateStatus = update(query as CFDictionary, attributes)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            // 既非成功也非「不存在」：钥匙串异常，如实留痕（不含密码内容）
            Logger(subsystem: "dev.sunyun.ProxyBridge", category: "keychain")
                .error("钥匙串更新失败（status \(updateStatus)）：记住密码未生效")
            return false
        }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = add(item as CFDictionary)
        if status != errSecSuccess {
            // 绝不静默：写入失败必须留痕（不含密码内容）；返回值供调用方如实呈现，
            // 避免界面上「已记住」与钥匙串实际状态不一致
            Logger(subsystem: "dev.sunyun.ProxyBridge", category: "keychain")
                .error("钥匙串写入失败（status \(status)）：记住密码未生效")
        }
        return status == errSecSuccess
    }

    func load(for profileID: UUID) -> String? {
        var query = baseQuery(for: profileID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(for profileID: UUID) {
        SecItemDelete(baseQuery(for: profileID) as CFDictionary)
    }

    func exists(for profileID: UUID) -> Bool {
        // 只查存在性，不取回/解密密码数据（旧实现经 load 把 kSecValueData
        // 整个读回并构造 String，仅为判断存在性白付一次解密与分配）
        var query = baseQuery(for: profileID)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }
}
