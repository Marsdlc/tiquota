import CryptoKit
import Foundation

/// 增量读取只在末尾追加的文件。文件被替换、截断或原地重写时，从头读取。
public struct TailReader: Sendable {
    public enum Change: Sendable, Equatable {
        case unchanged
        /// 有新内容。`restarted` 表示从头读取，之前的结果应该丢弃
        case read(restarted: Bool)
        case missing
    }

    private var offset: Int64 = 0
    private var inode: UInt64 = 0
    private var size: Int64 = -1
    private var modifiedAt = timespec()
    private var fingerprint: Data?

    public init() {}

    /// - Parameter onRestart: 从头读取之前调用，用来清除之前的结果
    public mutating func read(
        _ file: URL, onRestart: () -> Void, _ body: (UnsafeRawBufferPointer) throws -> Void
    ) rethrows -> Change {
        var info = stat()
        guard stat(file.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                self = TailReader()
                onRestart()
                return .missing
            }
            return .unchanged
        }
        let isSame = UInt64(info.st_ino) == inode
        if isSame, info.st_size == size, info.st_mtimespec.tv_sec == modifiedAt.tv_sec,
           info.st_mtimespec.tv_nsec == modifiedAt.tv_nsec { return .unchanged }
        // 大小没变而修改时间变了，说明改动了已有的内容
        let continues = isSame && info.st_size > size
            && fingerprint != nil && fingerprint == LogReader.fingerprint(of: file.path, before: offset)
        if !continues {
            offset = 0
            onRestart()
        }
        guard let end = try? LogReader.forEachLine(in: file, from: offset, body) else {
            // 读取失败时，下次从头再来
            self = TailReader()
            return .read(restarted: !continues)
        }
        offset = end
        (inode, size, modifiedAt) = (UInt64(info.st_ino), info.st_size, info.st_mtimespec)
        fingerprint = LogReader.fingerprint(of: file.path, before: offset)
        return .read(restarted: !continues)
    }
}

extension LogReader {
    /// 读取位置之前最多 1 KB 内容的摘要，用来发现文件被原地重写。
    static func fingerprint(of path: String, before offset: Int64) -> Data? {
        // 没有内容可比较时不打开文件。对正在使用的 SQLite 文件多一次打开和关闭，
        // 会解除本进程其他连接持有的文件锁
        guard offset > 0 else { return Data() }
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: Int(min(offset, 1024)))
        guard pread(fd, &buffer, buffer.count, offset - Int64(buffer.count)) == buffer.count else { return nil }
        return Data(SHA256.hash(data: buffer))
    }
}
