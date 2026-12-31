import Foundation

/// 只读访问其他程序的 SQLite 数据库，不修改其中的数据，也不会让对方的写入失败。
package enum SQLiteSnapshot {
    /// 读取期间文件被修改，内容不可靠，应稍后重试
    package struct Changed: Error {}

    private struct Version: Equatable {
        var size: Int64 = 0
        var seconds = 0
        var nanoseconds = 0

        init(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return }
            (size, seconds, nanoseconds) = (info.st_size, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }

    /// 全部查询读到的是同一时刻的内容。`body` 失败重试时会重新执行，不能依赖之前的结果。
    package static func read<T>(_ file: URL, empty: T, _ body: (SQLiteDatabase) throws -> T) throws -> T {
        let log = file.path + "-wal"
        let version = Version(file.path)
        guard version.size > 0 else { return empty }
        // WAL 模式下，新内容必须先写进 `-wal` 才会合并到主文件。`-wal` 为空时主文件不会变化，
        // 可以不加锁直接读，也不会更新旁边的 `-shm`。读完再核对，发现期间有写入就作废
        if usesWriteAheadLog(file), Version(log).size == 0 {
            let result = try body(SQLiteDatabase(readOnly: file, isImmutable: true))
            guard Version(file.path) == version, Version(log).size == 0 else { throw Changed() }
            return result
        }
        // 正在使用，或者不是 WAL 模式：按 SQLite 的规则加读锁。
        // 这时 SQLite 可能会更新 `-shm`，它只用于协调，不含数据
        let database = try SQLiteDatabase(readOnly: file, isImmutable: false)
        // 放在一个读事务里，否则两次查询之间可能插入新的写入
        try database.execute("BEGIN")
        defer { try? database.execute("ROLLBACK") }
        return try body(database)
    }

    /// 文件头第 18、19 字节都是 2 表示 WAL 模式。
    ///
    /// 在打开数据库连接之前调用：关闭文件会解除本进程对它的锁。
    private static func usesWriteAheadLog(_ file: URL) -> Bool {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var bytes: [UInt8] = [0, 0]
        return pread(fd, &bytes, 2, 18) == 2 && bytes == [2, 2]
    }
}
