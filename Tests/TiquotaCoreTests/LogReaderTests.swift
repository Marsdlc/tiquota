import Foundation
import Testing
@testable import TiquotaCore

@Suite struct LogReaderTests {
    /// 三行 JSON 的 zstd 压缩结果，最后一行没有换行符
    private static let archive = Data(base64Encoded: "KLUv/QRYuQAAeyJuIjoxfQp7Im4iOjJ9CnsibiI6M30bZazj")!

    private func withFile(_ name: String, _ data: Data, _ body: (URL) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + name)
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        try body(file)
    }

    private func read(_ file: URL, from offset: Int64 = 0) throws -> (lines: [String], offset: Int64) {
        var lines: [String] = []
        let end = try LogReader.forEachLine(in: file, from: offset) { lines.append(String(decoding: $0, as: UTF8.self)) }
        return (lines, end)
    }

    @Test func 只处理完整的行并能继续读取() throws {
        try withFile(".jsonl", Data("一\n\n二\n写了一半".utf8)) { file throws in
            let first = try read(file)
            #expect(first.lines == ["一", "二"])
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("现在写完\n三".utf8))
            try handle.close()
            let second = try read(file, from: first.offset)
            #expect(second.lines == ["写了一半现在写完"])
            #expect(try read(file, from: second.offset).lines.isEmpty)
        }
    }

    @Test func 超过缓冲区的长行() throws {
        let long = String(repeating: "长", count: 1_500_000)
        try withFile(".jsonl", Data("短\n\(long)\n尾\n".utf8)) { file throws in
            let result = try read(file)
            #expect(result.lines == ["短", long, "尾"])
            #expect(result.offset == Int64(try Data(contentsOf: file).count))
        }
    }

    @Test func 读取压缩文件() throws {
        try withFile(".jsonl.zst", Self.archive) { file throws in
            let lines = try read(file).lines
            #expect(lines == [#"{"n":1}"#, #"{"n":2}"#, #"{"n":3}"#])
        }
    }

    @Test func 损坏或不存在的文件报错() throws {
        try withFile(".jsonl.zst", Self.archive.dropLast(6)) { file throws in
            #expect(throws: LogReadError.corruptedArchive) { try read(file) }
        }
        #expect(throws: LogReadError.cannotOpen(errno: ENOENT)) { try read(URL(filePath: "/不存在.jsonl")) }
    }

    @Test(arguments: [
        "2026-12-30T12:00:00Z", "2024-02-29T23:59:59.999Z", "2000-03-01T00:00:00.5Z", "1970-01-01T00:00:00.000Z",
        "2026-12-30T20:00:00+08:00",
    ])
    func 时间解析与系统一致(text: String) throws {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))
        let expected = try Date(text, strategy: style)
        let actual = try #require(LogTimestamp.parse(text))
        #expect(abs(actual.timeIntervalSince(expected)) < 0.0005)
        let line = Data(#"{"timestamp":"\#(text)","type":"x"}"#.utf8)
        #expect(line.withUnsafeBytes { LogTimestamp.first(in: $0) } == actual)
    }

    @Test(arguments: ["", "2026-13-01T00:00:00Z", "不是时间"])
    func 无效时间(text: String) {
        #expect(LogTimestamp.parse(text) == nil)
    }
}
