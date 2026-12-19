import Compression
import Foundation

/// Reads a zip archive held in memory: its entries (stored or deflated), no ZIP64, no encryption.
/// Enough for iWork documents (`IWorkDocument`): their single-file form and a package's Index.zip.
nonisolated struct ZipReader {
    struct Entry: Equatable, Sendable {
        var name: String
        var method: UInt16
        var crc: UInt32
        var compressedSize: Int
        var size: Int
        var offset: Int
        /// MS-DOS time and date, as written.
        var time: UInt16
        var date: UInt16

        var isFolder: Bool { name.hasSuffix("/") }
    }

    private let data: Data
    let entries: [Entry]

    /// Nil for what isn't a zip archive this reads.
    init?(_ data: Data) {
        self.data = data
        guard let entries = Self.centralDirectory(data) else { return nil }
        self.entries = entries
    }

    /// The entry's contents; nil when they can't be read or don't add up.
    func contents(of entry: Entry) -> Data? {
        let header = entry.offset
        guard let signature = data.u32(header), signature == 0x0403_4B50,
              let nameLength = data.u16(header + 26), let extraLength = data.u16(header + 28) else { return nil }
        let start = header + 30 + Int(nameLength) + Int(extraLength)
        guard start >= 0, entry.compressedSize >= 0, start + entry.compressedSize <= data.count else { return nil }
        let packed = data.subdata(in: data.startIndex + start ..< data.startIndex + start + entry.compressedSize)
        let contents: Data
        switch entry.method {
        case 0: contents = packed
        case 8:
            guard let inflated = Self.inflate(packed, size: entry.size) else { return nil }
            contents = inflated
        default: return nil
        }
        guard contents.count == entry.size, ZipCRC32.checksum(contents) == entry.crc else { return nil }
        return contents
    }

    func contents(named name: String) -> Data? {
        entries.first { $0.name == name }.flatMap(contents(of:))
    }

    private static func centralDirectory(_ data: Data) -> [Entry]? {
        // The end record is the last thing in the file, before a comment of at most 65 535 bytes.
        guard data.count >= 22 else { return nil }
        let lowest = max(0, data.count - 22 - 0xFFFF)
        var end: Int?
        var index = data.count - 22
        while index >= lowest {
            if data.u32(index) == 0x0605_4B50 {
                end = index
                break
            }
            index -= 1
        }
        guard let end, let count = data.u16(end + 10), let start = data.u32(end + 16) else { return nil }
        guard count != 0xFFFF, start != 0xFFFF_FFFF else { return nil }
        var entries: [Entry] = []
        var record = Int(start)
        for _ in 0..<Int(count) {
            guard data.u32(record) == 0x0201_4B50,
                  let flags = data.u16(record + 8), let method = data.u16(record + 10),
                  let time = data.u16(record + 12), let date = data.u16(record + 14),
                  let crc = data.u32(record + 16), let packed = data.u32(record + 20),
                  let size = data.u32(record + 24),
                  let nameLength = data.u16(record + 28), let extraLength = data.u16(record + 30),
                  let commentLength = data.u16(record + 32), let offset = data.u32(record + 42),
                  record + 46 + Int(nameLength) <= data.count else { return nil }
            guard flags & 0x1 == 0, packed != 0xFFFF_FFFF, size != 0xFFFF_FFFF, offset != 0xFFFF_FFFF else {
                return nil
            }
            let nameStart = data.startIndex + record + 46
            let nameBytes = data.subdata(in: nameStart ..< nameStart + Int(nameLength))
            let name = String(bytes: nameBytes, encoding: flags & 0x800 != 0 ? .utf8 : .isoLatin1)
                ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            entries.append(Entry(name: name, method: method, crc: crc, compressedSize: Int(packed), size: Int(size),
                                 offset: Int(offset), time: time, date: date))
            record += 46 + Int(nameLength) + Int(extraLength) + Int(commentLength)
        }
        return entries
    }

    /// Raw DEFLATE (what zip calls method 8) to `size` bytes.
    static func inflate(_ packed: Data, size: Int) -> Data? {
        guard size > 0 else { return packed.isEmpty || packed == Data([0x03, 0x00]) ? Data() : nil }
        guard !packed.isEmpty else { return nil }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                compression_decode_buffer(
                    target.bindMemory(to: UInt8.self).baseAddress!, size,
                    source.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? output : nil
    }
}

/// Writes a zip archive entry by entry, stored (not compressed), names in UTF-8: the same entries
/// with the same dates make the same bytes. No ZIP64: at most 65 534 entries and 4 GB.
nonisolated struct ZipWriter {
    enum Failure: Error {
        case tooLarge
    }

    private let handle: FileHandle
    private var central = Data()
    private var count = 0
    private var offset: UInt64 = 0

    init(creating url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
    }

    mutating func add(_ name: String, _ contents: Data, modified: Date) throws {
        let (time, date) = Self.dosTime(modified)
        try add(name, contents, time: time, date: date)
    }

    mutating func add(_ name: String, _ contents: Data, time: UInt16, date: UInt16) throws {
        let nameBytes = Data(name.utf8)
        guard count < 0xFFFE, contents.count < 0xFFFF_FFFF, nameBytes.count <= 0xFFFF,
              offset + UInt64(30 + nameBytes.count + contents.count) < 0xFFFF_FFFF else { throw Failure.tooLarge }
        let crc = ZipCRC32.checksum(contents)
        var local = Data()
        local.append32(0x0403_4B50)
        local.append16(20)
        local.append16(0x0800)
        local.append16(0)
        local.append16(time)
        local.append16(date)
        local.append32(crc)
        local.append32(UInt32(contents.count))
        local.append32(UInt32(contents.count))
        local.append16(UInt16(nameBytes.count))
        local.append16(0)
        local.append(nameBytes)
        try handle.write(contentsOf: local)
        try handle.write(contentsOf: contents)

        central.append32(0x0201_4B50)
        central.append16(0x0314) // made on Unix, version 2.0
        central.append16(20)
        central.append16(0x0800)
        central.append16(0)
        central.append16(time)
        central.append16(date)
        central.append32(crc)
        central.append32(UInt32(contents.count))
        central.append32(UInt32(contents.count))
        central.append16(UInt16(nameBytes.count))
        central.append16(0)
        central.append16(0)
        central.append16(0)
        central.append16(0)
        central.append32(UInt32(0o100644) << 16)
        central.append32(UInt32(offset))
        central.append(nameBytes)

        offset += UInt64(local.count + contents.count)
        count += 1
    }

    /// Writes the directory and closes the file.
    mutating func finish() throws {
        guard offset + UInt64(central.count) < 0xFFFF_FFFF else { throw Failure.tooLarge }
        var end = Data()
        end.append32(0x0605_4B50)
        end.append16(0)
        end.append16(0)
        end.append16(UInt16(count))
        end.append16(UInt16(count))
        end.append32(UInt32(central.count))
        end.append32(UInt32(offset))
        end.append16(0)
        try handle.write(contentsOf: central)
        try handle.write(contentsOf: end)
        try handle.close()
    }

    /// MS-DOS time and date in UTC (the same file makes the same bytes wherever the device is),
    /// from 1980 (what came before can't be written).
    static func dosTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = parts.year, year >= 1980, year <= 2107 else { return (0, 0x21) }
        let time = (parts.hour ?? 0) << 11 | (parts.minute ?? 0) << 5 | (parts.second ?? 0) / 2
        let day = (year - 1980) << 9 | (parts.month ?? 1) << 5 | (parts.day ?? 1)
        return (UInt16(time), UInt16(day))
    }
}

/// CRC-32 (IEEE), as zip has it.
nonisolated enum ZipCRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { buffer in
            for byte in buffer {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

nonisolated extension Data {
    /// Little-endian, at an offset from the start; nil past the end.
    fileprivate func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        let first = startIndex + offset
        return UInt16(self[first]) | UInt16(self[first + 1]) << 8
    }

    fileprivate func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let first = startIndex + offset
        return UInt32(self[first]) | UInt32(self[first + 1]) << 8
            | UInt32(self[first + 2]) << 16 | UInt32(self[first + 3]) << 24
    }

    fileprivate mutating func append16(_ value: UInt16) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    fileprivate mutating func append32(_ value: UInt32) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF),
                            UInt8(value >> 16 & 0xFF), UInt8(value >> 24)])
    }
}
