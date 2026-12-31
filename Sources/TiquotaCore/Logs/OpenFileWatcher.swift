import Foundation

/// 监听一直保持打开的文件，与 `DirectoryWatcher` 配合使用。
///
/// FSEvents 要等写入方关闭文件才会通知（实测）。SQLite 的 `-wal` 和部分会话日志在会话期间一直不关闭，
/// 只靠 FSEvents 会在结束后才更新。这里用 kqueue 监听最近活跃的少量文件，写入后立即得知。
/// 释放对象时停止监听。
final class OpenFileWatcher: @unchecked Sendable {
    /// 每个文件占用一个描述符，图形界面程序默认只能打开 256 个
    static let maximumFiles = 48

    private let queue = DispatchQueue(label: "tiquota.open-files", qos: .utility)
    private let latency: TimeInterval
    private let onChange: @Sendable (Set<String>) -> Void
    // 以下只在 queue 上访问
    private var sources: [String: any DispatchSourceFileSystemObject] = [:]
    private var changed: Set<String> = []

    /// - Parameter latency: 合并通知的等待时间（秒）
    init(latency: TimeInterval = 0.3, onChange: @escaping @Sendable (Set<String>) -> Void) {
        self.latency = latency
        self.onChange = onChange
    }

    deinit { sources.values.forEach { $0.cancel() } }

    /// 更换监听的文件，不在列表里的停止监听。
    func watch(_ files: [String]) {
        queue.async { [weak self] in self?.update(Set(files.prefix(Self.maximumFiles))) }
    }

    private func update(_ files: Set<String>) {
        for path in sources.keys where !files.contains(path) { stop(path) }
        for path in files where sources[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: queue)
            source.setEventHandler { [weak self, weak source] in
                // 文件被删除或替换后，描述符指向的已经不是这个路径，等 FSEvents 发现新文件
                if let source, !source.data.isDisjoint(with: [.delete, .rename]) { self?.stop(path) }
                self?.report(path)
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources[path] = source
            // 开始监听之前可能已经有写入，补查一次
            report(path)
        }
    }

    private func stop(_ path: String) { sources.removeValue(forKey: path)?.cancel() }

    private func report(_ path: String) {
        if changed.isEmpty {
            queue.asyncAfter(deadline: .now() + latency) { [weak self] in
                guard let self else { return }
                let paths = changed
                changed = []
                onChange(paths)
            }
        }
        changed.insert(path)
    }
}
