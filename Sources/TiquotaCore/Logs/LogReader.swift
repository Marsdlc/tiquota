import CZstd
import Darwin
import Foundation

public enum LogReadError: Error, Equatable {
    case cannotOpen(errno: Int32)
    case readFailed(errno: Int32)
    case corruptedArchive
}

/// 按行读取日志。整个过程只读，不会修改原文件。
public enum LogReader {
    private static let chunkSize = 1 << 20

    /// 逐行读取，返回下次继续的位置。
    ///
    /// 普通文件只处理以换行结尾的完整行，末尾写了一半的行留到下次。
    /// `.zst` 不会再变化，每次从头完整读取。
    public static func forEachLine(
        in file: URL, from offset: Int64, _ body: (UnsafeRawBufferPointer) throws -> Void
    ) throws -> Int64 {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw LogReadError.cannotOpen(errno: errno) }
        defer { close(fd) }
        if file.pathExtension == "zst" {
            try readArchive(fd, body)
            return 0
        }
        guard lseek(fd, offset, SEEK_SET) == offset else { throw LogReadError.readFailed(errno: errno) }
        var splitter = LineSplitter()
        while true {
            let count = try splitter.fill(chunkSize) { pointer, capacity in
                let count = Darwin.read(fd, pointer, capacity)
                if count < 0, errno != EINTR { throw LogReadError.readFailed(errno: errno) }
                return count < 0 ? nil : count
            }
            if count == 0 { break }
            try splitter.drain(body)
        }
        return offset + splitter.consumed
    }

    private static func readArchive(_ fd: Int32, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let reader = CBZstdCreate() else { throw LogReadError.readFailed(errno: ENOMEM) }
        defer { CBZstdFree(reader) }
        func check(_ status: Int32) throws -> Int {
            if status == -1 { throw LogReadError.corruptedArchive }
            if status < 0 { throw LogReadError.readFailed(errno: errno) }
            return Int(status)
        }
        _ = try check(CBZstdReset(reader, fd))
        var splitter = LineSplitter()
        while try splitter.fill(chunkSize, { try check(CBZstdRead(reader, $0, $1)) }) > 0 {
            try splitter.drain(body)
        }
        try splitter.finish(body)
    }
}

/// 把连续的数据块切成行。超长的行会跨越多个数据块，已经查找过的部分不重复查找。
private struct LineSplitter {
    private var buffer = [UInt8]()
    private var used = 0
    private var scanned = 0
    private(set) var consumed: Int64 = 0

    /// `read` 返回 nil 表示需要重试。
    mutating func fill(_ size: Int, _ read: (UnsafeMutableRawPointer, Int) throws -> Int?) throws -> Int {
        if buffer.count < used + size {
            buffer.append(contentsOf: repeatElement(0, count: max(used + size - buffer.count, buffer.count)))
        }
        while true {
            let start = used
            let count = try buffer.withUnsafeMutableBytes { try read($0.baseAddress! + start, size) }
            guard let count else { continue }
            used += count
            return count
        }
    }

    mutating func drain(_ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        var lineStart = 0
        try buffer.withUnsafeBytes { bytes in
            let base = bytes.baseAddress!
            var position = scanned
            while position < used, let newline = memchr(base + position, 0x0A, used - position) {
                let end = newline - UnsafeMutableRawPointer(mutating: base)
                if end > lineStart { try body(UnsafeRawBufferPointer(rebasing: bytes[lineStart..<end])) }
                lineStart = end + 1
                position = lineStart
            }
        }
        if lineStart > 0 {
            let rest = used - lineStart
            buffer.withUnsafeMutableBytes { bytes in
                _ = memmove(bytes.baseAddress!, bytes.baseAddress! + lineStart, rest)
            }
            used = rest
            consumed += Int64(lineStart)
        }
        scanned = used
    }

    mutating func finish(_ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard used > 0 else { return }
        try buffer.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[0..<used])) }
        used = 0
    }
}

extension UnsafeRawBufferPointer {
    /// 是否包含指定的字节。用来在解码 JSON 之前快速排除无关的行。
    /// - Parameter limit: 只检查开头这么多字节
    public func contains(_ needle: StaticString, limit: Int = .max) -> Bool {
        let length = Swift.min(count, limit)
        guard let baseAddress, length > 0 else { return false }
        return memmem(baseAddress, length, needle.utf8Start, needle.utf8CodeUnitCount) != nil
    }
}

/// 解析日志里的时间，例如 `2026-12-30T12:00:00.123Z`。
///
/// 日志有几十万行，系统的 ISO 8601 解析太慢，所以固定格式直接计算，其他格式再交给系统。
public enum LogTimestamp {
    public static func parse(_ text: String) -> Date? {
        var text = text
        if let date = text.withUTF8({ parseFixed(UnsafeRawBufferPointer($0)) }) { return date }
        return (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    /// 取出行内第一个 `"timestamp":"…"`，不解码整行。
    public static func first(in line: UnsafeRawBufferPointer) -> Date? {
        let needle: StaticString = "\"timestamp\":\""
        guard let base = line.baseAddress,
              let found = memmem(base, line.count, needle.utf8Start, needle.utf8CodeUnitCount) else { return nil }
        let start = UnsafeRawPointer(found) - base + needle.utf8CodeUnitCount
        guard let quote = memchr(base + start, 0x22, line.count - start) else { return nil }
        let value = UnsafeRawBufferPointer(rebasing: line[start..<(UnsafeRawPointer(quote) - base)])
        return parseFixed(value) ?? parse(String(decoding: value, as: UTF8.self))
    }

    private static func parseFixed(_ bytes: UnsafeRawBufferPointer) -> Date? {
        guard bytes.count >= 20, bytes.last == 0x5A,
              bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54, bytes[13] == 0x3A, bytes[16] == 0x3A
        else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for byte in bytes[range] {
                guard (0x30...0x39).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second <= 60
        else { return nil }
        var fraction = 0.0
        if bytes.count > 20 {
            let digits = 20..<(bytes.count - 1)
            guard bytes[19] == 0x2E, digits.count <= 9, let value = number(digits) else { return nil }
            fraction = Double(value) / pow(10, Double(digits.count))
        }
        // 公历日期转为 1970 年起的天数
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
        return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3600 + minute * 60 + second) + fraction)
    }
}
