import CoreServices
import Foundation

/// 用 FSEvents 递归监听目录。释放对象时停止监听。
final class DirectoryWatcher: @unchecked Sendable {
    enum Change: Sendable, Equatable {
        case files(Set<String>)
        /// 系统丢弃了部分事件，需要完整扫描
        case needsFullScan
    }

    private final class Handler {
        let onChange: @Sendable (Change) -> Void
        init(_ onChange: @escaping @Sendable (Change) -> Void) { self.onChange = onChange }
    }

    private let stream: FSEventStreamRef
    private let queue = DispatchQueue(label: "tiquota.watcher", qos: .utility)

    /// - Parameter latency: 合并事件的等待时间（秒）
    init?(directories: [String], latency: TimeInterval = 0.3, onChange: @escaping @Sendable (Change) -> Void) {
        // 回调可能在释放之后到达，由事件流自己持有处理对象
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(Handler(onChange)).toOpaque(), retain: nil,
            release: { info in info.map { Unmanaged<Handler>.fromOpaque($0).release() } }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
            let lost = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
            if (0..<count).contains(where: { Int(flags[$0]) & lost != 0 }) {
                handler.onChange(.needsFullScan)
            } else {
                handler.onChange(.files(Set(paths)))
            }
        }
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, directories as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, FSEventStreamCreateFlags(flags))
        else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
