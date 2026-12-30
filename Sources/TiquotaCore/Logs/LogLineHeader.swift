import Darwin
import Foundation

/// 一行日志的类型和时间。
///
/// 只读取顶层的 `type`、`timestamp`，以及 `payload` 里的 `type`，不解码整行。
/// 日志正文和工具参数里可能出现同名字段，所以不能用搜索字符串的方式判断类型。
public struct LogLineHeader {
    public private(set) var type = ""
    public private(set) var payloadType = ""
    private var timestampBytes: UnsafeRawBufferPointer?

    public var timestamp: Date? { timestampBytes.flatMap(LogTimestamp.parse(bytes:)) }

    /// 不是 JSON 对象时返回 nil。只能在当前行的处理过程中使用。
    /// - Parameter readsPayload: 是否需要 `payload` 里的类型。不需要时可以更早结束。
    public init?(_ line: UnsafeRawBufferPointer, readsPayload: Bool = false) {
        var scanner = JSONScanner(line)
        var type: UnsafeRawBufferPointer?, payloadType: UnsafeRawBufferPointer?, timestamp: UnsafeRawBufferPointer?
        let isObject = scanner.scanObject { key, scanner in
            if key.elementsEqual("type".utf8) {
                type = scanner.scanString()
            } else if key.elementsEqual("timestamp".utf8) {
                timestamp = scanner.scanString()
            } else if readsPayload, key.elementsEqual("payload".utf8) {
                _ = scanner.scanObject { key, scanner in
                    if key.elementsEqual("type".utf8) { payloadType = scanner.scanString() }
                    return payloadType != nil
                }
                // 提前结束时停在对象中间，后面的顶层字段要重新定位
                scanner.leaveObject()
            }
            return type != nil && timestamp != nil && (!readsPayload || payloadType != nil)
        }
        guard isObject else { return nil }
        self.type = type.map { String(decoding: $0, as: UTF8.self) } ?? ""
        self.payloadType = payloadType.map { String(decoding: $0, as: UTF8.self) } ?? ""
        timestampBytes = timestamp
    }
}

/// 只会向前移动的 JSON 扫描器，只负责跳过内容和取出字符串，不检查语法细节。
struct JSONScanner {
    private let bytes: UnsafeRawBufferPointer
    private var position = 0
    /// 当前打开、还没有结束的嵌套对象数，用于提前结束后跳到末尾
    private var openObjects = 0

    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    /// 逐个访问对象的字段。`visit` 可以读取字段值，没有读取时自动跳过；返回 true 表示提前结束。
    /// 当前位置不是对象时返回 false。
    mutating func scanObject(_ visit: (UnsafeRawBufferPointer, inout JSONScanner) -> Bool) -> Bool {
        skipSpace()
        guard take(0x7B) else { return false }
        openObjects += 1
        while true {
            skipSpace()
            if take(0x7D) {
                openObjects -= 1
                return true
            }
            guard let key = scanString() else { return false }
            skipSpace()
            guard take(0x3A) else { return false }
            skipSpace()
            let before = position
            if visit(key, &self) { return true }
            if position == before { skipValue() }
            guard position > before else { return false }
            skipSpace()
            _ = take(0x2C)
        }
    }

    /// 嵌套对象提前结束后，跳到它的末尾。
    mutating func leaveObject() {
        guard openObjects > 1 else { return }
        skipNested(depth: openObjects - 1)
        openObjects = 1
    }

    /// 返回引号内的原始字节，不处理转义。当前位置不是字符串时返回 nil。
    mutating func scanString() -> UnsafeRawBufferPointer? {
        guard take(0x22) else { return nil }
        let start = position
        while position < bytes.count {
            guard let quote = memchr(bytes.baseAddress! + position, 0x22, bytes.count - position) else { break }
            let end = UnsafeRawPointer(quote) - bytes.baseAddress!
            position = end + 1
            // 前面有奇数个反斜杠时，这个引号是内容的一部分
            var slashes = 0
            while end - slashes > start, bytes[end - slashes - 1] == 0x5C { slashes += 1 }
            if slashes.isMultiple(of: 2) { return UnsafeRawBufferPointer(rebasing: bytes[start..<end]) }
        }
        position = bytes.count
        return nil
    }

    private mutating func skipValue() {
        guard position < bytes.count else { return }
        switch bytes[position] {
        case 0x22: _ = scanString()
        case 0x7B, 0x5B:
            position += 1
            skipNested(depth: 1)
        default:
            // 数字、布尔值和 null
            while position < bytes.count, ![0x2C, 0x7D, 0x5D].contains(bytes[position]) { position += 1 }
        }
    }

    private mutating func skipNested(depth: Int) {
        var depth = depth
        while depth > 0, position < bytes.count {
            switch bytes[position] {
            case 0x22: _ = scanString()
            case 0x7B, 0x5B: depth += 1; position += 1
            case 0x7D, 0x5D: depth -= 1; position += 1
            default: position += 1
            }
        }
    }

    private mutating func skipSpace() {
        while position < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[position]) { position += 1 }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard position < bytes.count, bytes[position] == byte else { return false }
        position += 1
        return true
    }
}
