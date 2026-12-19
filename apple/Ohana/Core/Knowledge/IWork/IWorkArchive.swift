import Foundation

/// The text in one of an iWork document's `.iwa` files (Pages, Numbers, Keynote since 2013): a series of
/// Snappy-compressed blocks, together a series of objects, each a protobuf `ArchiveInfo` naming its
/// messages' types and lengths, then the messages. Read without Apple's message definitions: only the
/// fields that hold text.
nonisolated enum IWorkArchive {
    /// `TSWP.StorageArchive`: a text (a page's body, a text box, a shape's, a slide's, a note), its
    /// field 3 the text's pieces.
    static let storageTypes: Set<UInt64> = [2001, 2005]
    /// `TST.TableDataList`: a table's list of strings (field 1 its kind, 1 = strings; field 3 the
    /// entries, each with its string in field 3).
    static let tableStrings: UInt64 = 6005

    /// The texts in the file, in its order; nil when it isn't an `.iwa` file this reads.
    static func texts(_ iwa: Data) -> [String]? {
        guard let stream = uncompressed([UInt8](iwa)), let objects = objects(stream) else { return nil }
        var texts: [String] = []
        for object in objects {
            if storageTypes.contains(object.type) {
                let pieces = fields(object.payload)?.compactMap { $0.number == 3 ? $0.string : nil } ?? []
                if !pieces.isEmpty { texts.append(pieces.joined()) }
            } else if object.type == tableStrings, let fields = fields(object.payload),
                      fields.contains(where: { $0.number == 1 && $0.value == 1 }) {
                let strings = fields.filter { $0.number == 3 }.compactMap { entry in
                    entry.bytes.flatMap(Self.fields)?.first { $0.number == 3 }?.string
                }
                if !strings.isEmpty { texts.append(strings.joined(separator: "\n")) }
            }
        }
        return texts
    }

    // MARK: Blocks

    /// The blocks one after the other: a 0 byte, the block's length in 3 bytes (little-endian), the
    /// block in Snappy's raw format.
    static func uncompressed(_ bytes: [UInt8]) -> [UInt8]? {
        var output: [UInt8] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index] == 0, index + 4 <= bytes.count else { return nil }
            let length = Int(bytes[index + 1]) | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3]) << 16
            let start = index + 4
            guard start + length <= bytes.count, let block = snappy(bytes[start ..< start + length]) else { return nil }
            output += block
            index = start + length
        }
        return output
    }

    /// A raw Snappy block: its length as a varint, then literals and copies.
    static func snappy(_ block: ArraySlice<UInt8>) -> [UInt8]? {
        var index = block.startIndex
        guard let size = varint(block, &index), size <= 1 << 28 else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(Int(size))
        while index < block.endIndex {
            let tag = block[index]
            index += 1
            if tag & 3 == 0 {
                guard let literal = literal(block, tag: tag, &index) else { return nil }
                output += literal
            } else {
                guard let copy = copy(block, tag: tag, &index), copy.offset > 0, copy.offset <= output.count,
                      output.count + copy.length <= Int(size) else { return nil }
                for _ in 0..<copy.length { output.append(output[output.count - copy.offset]) }
            }
        }
        return output.count == Int(size) ? output : nil
    }

    /// A literal's bytes: its length in the tag, or in the 1–4 bytes after it.
    private static func literal(_ block: ArraySlice<UInt8>, tag: UInt8, _ index: inout Int) -> ArraySlice<UInt8>? {
        var length = Int(tag >> 2)
        if length >= 60 {
            let bytes = length - 59
            guard index + bytes <= block.endIndex else { return nil }
            length = 0
            for shift in 0..<bytes { length |= Int(block[index + shift]) << (8 * shift) }
            index += bytes
        }
        length += 1
        guard index + length <= block.endIndex else { return nil }
        defer { index += length }
        return block[index ..< index + length]
    }

    /// A copy's length and how far back it starts (1, 2 or 4 bytes of offset).
    private static func copy(_ block: ArraySlice<UInt8>, tag: UInt8,
                             _ index: inout Int) -> (length: Int, offset: Int)? {
        let width = tag & 3 == 1 ? 1 : tag & 3 == 2 ? 2 : 4
        guard index + width <= block.endIndex else { return nil }
        defer { index += width }
        if tag & 3 == 1 {
            return (Int((tag >> 2) & 7) + 4, Int(tag >> 5) << 8 | Int(block[index]))
        }
        var offset = 0
        for shift in 0..<width { offset |= Int(block[index + shift]) << (8 * shift) }
        return (Int(tag >> 2) + 1, offset)
    }

    // MARK: Objects

    struct Object {
        var type: UInt64
        var payload: ArraySlice<UInt8>
    }

    /// Each object: its `ArchiveInfo`'s length as a varint, the `ArchiveInfo` (field 2: a
    /// `MessageInfo` per message, field 1 its type, field 3 its length), then the messages.
    static func objects(_ stream: [UInt8]) -> [Object]? {
        var objects: [Object] = []
        var index = stream.startIndex
        while index < stream.endIndex {
            guard let length = varint(stream[...], &index), index + Int(length) <= stream.endIndex,
                  let info = fields(stream[index ..< index + Int(length)]) else { return nil }
            index += Int(length)
            for message in info where message.number == 2 {
                guard let parts = message.bytes.flatMap(fields),
                      let type = parts.first(where: { $0.number == 1 })?.value,
                      let size = parts.first(where: { $0.number == 3 })?.value,
                      index + Int(size) <= stream.endIndex else { return nil }
                objects.append(Object(type: type, payload: stream[index ..< index + Int(size)]))
                index += Int(size)
            }
        }
        return objects
    }

    // MARK: Protobuf

    struct Field {
        var number: UInt64
        /// A varint's value.
        var value: UInt64?
        /// A length-delimited field's bytes.
        var bytes: ArraySlice<UInt8>?

        var string: String? {
            bytes.flatMap { String(bytes: $0, encoding: .utf8) }
        }
    }

    /// The message's fields; nil when it isn't a protobuf message.
    static func fields(_ message: ArraySlice<UInt8>) -> [Field]? {
        var fields: [Field] = []
        var index = message.startIndex
        while index < message.endIndex {
            guard let key = varint(message, &index), let field = field(key, in: message, &index) else { return nil }
            fields.append(field)
        }
        return fields
    }

    /// The field after its key; a fixed-width one without its value (no text is ever one).
    private static func field(_ key: UInt64, in message: ArraySlice<UInt8>, _ index: inout Int) -> Field? {
        let number = key >> 3
        switch key & 7 {
        case 0:
            return varint(message, &index).map { Field(number: number, value: $0) }
        case 1, 5:
            let width = key & 7 == 1 ? 8 : 4
            guard index + width <= message.endIndex else { return nil }
            index += width
            return Field(number: number)
        case 2:
            guard let length = varint(message, &index), length <= UInt64(message.endIndex - index) else {
                return nil
            }
            defer { index += Int(length) }
            return Field(number: number, bytes: message[index ..< index + Int(length)])
        default:
            return nil
        }
    }

    static func varint(_ bytes: ArraySlice<UInt8>, _ index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.endIndex, shift < 64 {
            let byte = bytes[index]
            index += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return value }
            shift += 7
        }
        return nil
    }
}
