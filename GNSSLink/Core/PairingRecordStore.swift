import Foundation
import Security

/// RPPairing 配对记录的本地存储。
///
/// 存进钥匙串而不是 UserDefaults：里面是设备私钥，
/// 用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 保证
/// 只在本机、且首次解锁后才可读，不进 iCloud 备份。
final class PairingRecordStore {

    private let service = "cn.iqiq.gnsslink.rppairing"
    private let account = "current-device"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    /// 读取已保存的记录，没有则返回 nil
    func load() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
            return nil
        }
        return result as? Data
    }

    /// 保存记录，覆盖旧的
    func save(_ data: Data) throws {
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }

        guard updateStatus == errSecItemNotFound else {
            throw StoreError.keychain(updateStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw StoreError.keychain(addStatus)
        }
    }

    func remove() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    var hasRecord: Bool { load() != nil }

    enum StoreError: LocalizedError {
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .keychain(let status):
                let text = SecCopyErrorMessageString(status, nil) as String? ?? "未知"
                return "钥匙串操作失败：\(text)（\(status)）"
            }
        }
    }
}
