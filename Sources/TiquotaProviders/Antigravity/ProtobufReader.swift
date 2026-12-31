/// 只读取需要的字段的 protobuf 解码。Antigravity 没有公开格式定义，所以按字段编号读取。
struct ProtobufReader {
    enum Value {
        case integer(UInt64)
        case bytes(ArraySlice<UInt8>)
        /// 固定长度的数值，目前用不到
        case fixed
    }

    struct Malformed: Error {}

    private let bytes: ArraySlice<UInt8>
    private var offset: Int

    private init(_ bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        offset = bytes.startIndex
    }

    /// 依次读出全部字段。内容不完整或格式不对时抛出错误。
    static func forEachField(_ bytes: ArraySlice<UInt8>, _ body: (Int, Value) throws -> Void) throws {
        var reader = ProtobufReader(bytes)
        while reader.offset < bytes.endIndex {
            let tag = try reader.varint()
            guard let number = Int(exactly: tag >> 3), number > 0 else { throw Malformed() }
            switch tag & 7 {
            case 0: try body(number, .integer(try reader.varint()))
            case 1:
                _ = try reader.take(8)
                try body(number, .fixed)
            case 2:
                guard let count = Int(exactly: try reader.varint()) else { throw Malformed() }
                try body(number, .bytes(try reader.take(count)))
            case 5:
                _ = try reader.take(4)
                try body(number, .fixed)
            default: throw Malformed()
            }
        }
    }

    private mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<10 {
            guard offset < bytes.endIndex else { throw Malformed() }
            let byte = bytes[offset]
            offset += 1
            if index == 9, byte > 1 { throw Malformed() }
            result |= UInt64(byte & 0x7F) << (index * 7)
            if byte < 0x80 { return result }
        }
        throw Malformed()
    }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.endIndex - offset else { throw Malformed() }
        defer { offset += count }
        return bytes[offset..<(offset + count)]
    }
}

extension ProtobufReader.Value {
    var count: Int? { if case .integer(let value) = self { Int(exactly: value) } else { nil } }
    var message: ArraySlice<UInt8>? { if case .bytes(let value) = self { value } else { nil } }
    var text: String? {
        message.flatMap { String(bytes: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}
