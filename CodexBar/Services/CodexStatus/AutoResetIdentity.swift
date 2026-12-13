import CryptoKit
import Foundation

/// 各设备必须为同一账户和凭证生成相同的标识
/// 更改 namespace 或 UUIDv5 的输入会使旧标识失效
nonisolated enum AutoResetIdentity {
    static let namespaceString = "c2904ab3-0a87-5648-997d-bd8515edd401"

    private static let namespace = UUID(uuidString: namespaceString)!

    static func idempotencyKey(forCreditID creditID: String) -> String {
        var input = uuidData(namespace)
        input.append(contentsOf: creditID.utf8)

        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return uuid(from: bytes).uuidString.lowercased()
    }

    static func accountIdentity(for account: CodexAccount) -> String {
        let email = account.email?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return "\(account.type)\u{0}\(email)"
    }

    /// UserDefaults 只保存通知去重用的哈希, 不保存账户和 creditId
    static func notificationToken(accountIdentity: String, creditID: String) -> String {
        var input = Data(accountIdentity.utf8)
        input.append(0)
        input.append(contentsOf: creditID.utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    private static func uuidData(_ uuid: UUID) -> Data {
        var bytes = uuid.uuid
        return withUnsafeBytes(of: &bytes) { Data($0) }
    }

    private static func uuid(from bytes: [UInt8]) -> UUID {
        precondition(bytes.count == 16)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
