import CryptoKit
import Darwin
import Foundation

/// Bridge 在首条用户消息发出前登记根线程 ID 的哈希, 让 Debug 和 Release 都能识别来源标为 user 的交互线程
nonisolated struct BridgeInteractiveThreadRegistry: Sendable {
    static let shared = Self(directory: AppStoragePaths.directoryURL().deletingLastPathComponent().appendingPathComponent("CodexBar Shared/Bridge/InteractiveThreads"))
    let directory: URL

    enum Availability {
        case absent, ready(Revision), unavailable
    }

    struct Revision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Duration
        let changed: Duration
    }

    var availability: Availability {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { return errno == ENOENT ? .absent : .unavailable }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .unavailable }
        return .ready(Revision(
            device: info.st_dev, inode: info.st_ino, size: info.st_size,
            modified: .seconds(info.st_mtimespec.tv_sec) + .nanoseconds(info.st_mtimespec.tv_nsec),
            changed: .seconds(info.st_ctimespec.tv_sec) + .nanoseconds(info.st_ctimespec.tv_nsec)
        ))
    }

    func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard case .ready = availability else { throw BridgeFailure("interactive_input_unavailable") }
    }

    func record(_ id: String) throws {
        // 各根线程使用独立的空文件, 并发创建与重复登记都不会覆盖其他线程
        try Data().write(to: marker(for: id), options: .atomic)
    }

    func contains(_ id: String) -> Bool {
        var info = stat()
        return lstat(marker(for: id).path, &info) == 0 || errno != ENOENT
    }

    private func marker(for id: String) -> URL {
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }
}
