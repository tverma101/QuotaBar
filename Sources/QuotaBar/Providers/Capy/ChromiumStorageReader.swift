import Foundation

/// Reads the values saved in a Chromium IndexedDB folder without opening the database, so it never
/// takes a lock from the running app. It returns every saved version of a value; callers deduplicate.
enum ChromiumStorageReader {
    enum ReadError: Error {
        case truncated, unsupportedCompression, damaged, fileVanished
    }

    /// Every serialized value stored inline in the LevelDB files. A partly written last log record is
    /// normal while the app is running, and ends that file.
    static func values(in file: URL) throws -> [ArraySlice<UInt8>] {
        let bytes = try read(file)
        switch file.pathExtension {
        case "log": return try logValues(bytes)
        case "ldb": return try tableValues(bytes)
        default: return []
        }
    }

    static func read(_ file: URL) throws -> [UInt8] {
        do {
            // Map the file instead of reading it into a temporary Data and copying it again into an
            // array: LevelDB files can be several MB each and are scanned repeatedly.
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            return [UInt8](data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // The database compacts itself, so a listed file can disappear before it is read.
            throw ReadError.fileVanished
        }
    }

    /// Google's Snappy block format.
    static func snappy(_ input: ArraySlice<UInt8>) throws -> [UInt8] {
        var cursor = ByteCursor(input)
        let length = try cursor.varint()
        guard length <= 256 * 1024 * 1024 else { throw ReadError.damaged }
        // Every write below is checked against `length` first.
        return try [UInt8](unsafeUninitializedCapacity: length) { output, written in
            while !cursor.isAtEnd {
                let tag = Int(try cursor.byte())
                let count: Int
                let offset: Int
                switch tag & 3 {
                case 0:
                    var literal = tag >> 2
                    if literal >= 60 { literal = try cursor.littleEndian(literal - 59) }
                    let bytes = try cursor.take(literal + 1)
                    guard bytes.count <= length - written else { throw ReadError.damaged }
                    _ = UnsafeMutableBufferPointer(rebasing: output[written..<(written + bytes.count)]).initialize(from: bytes)
                    written += bytes.count
                    continue
                case 1:
                    count = ((tag >> 2) & 7) + 4
                    offset = ((tag >> 5) << 8) | Int(try cursor.byte())
                case 2:
                    count = (tag >> 2) + 1
                    offset = try cursor.littleEndian(2)
                default:
                    count = (tag >> 2) + 1
                    offset = try cursor.littleEndian(4)
                }
                guard offset > 0, offset <= written, count <= length - written else { throw ReadError.damaged }
                // Copies may overlap their own output, so they go one byte at a time.
                for index in written..<(written + count) { output[index] = output[index - offset] }
                written += count
            }
            guard written == length else { throw ReadError.damaged }
        }
    }

    // MARK: - LevelDB

    private static func logValues(_ bytes: [UInt8]) throws -> [ArraySlice<UInt8>] {
        var values: [ArraySlice<UInt8>] = []
        var record: [UInt8] = []
        var index = 0
        while index + 7 <= bytes.count {
            let blockRemainder = 32_768 - index % 32_768
            if blockRemainder < 7 { index += blockRemainder; continue }
            let length = Int(bytes[index + 4]) | Int(bytes[index + 5]) << 8
            let type = bytes[index + 6]
            let end = index + 7 + length
            guard type != 0, end <= bytes.count else { break }
            let chunk = bytes[(index + 7)..<end]
            index = end
            switch type {
            case 1: values += try batchValues(chunk)
            case 2: record = Array(chunk)
            case 3: record += chunk
            case 4:
                record += chunk
                values += try batchValues(record[...])
            default: throw ReadError.damaged
            }
        }
        return values
    }

    private static func batchValues(_ batch: ArraySlice<UInt8>) throws -> [ArraySlice<UInt8>] {
        var cursor = ByteCursor(batch)
        _ = try cursor.take(8)
        let count = try cursor.littleEndian(4)
        var values: [ArraySlice<UInt8>] = []
        for _ in 0..<count {
            let isPut = try cursor.byte() == 1
            _ = try cursor.take(cursor.varint())
            if isPut { values.append(try cursor.take(cursor.varint())) }
        }
        return values
    }

    private static func tableValues(_ bytes: [UInt8]) throws -> [ArraySlice<UInt8>] {
        guard bytes.count >= 48 else { throw ReadError.truncated }
        var footer = ByteCursor(bytes[(bytes.count - 48)...])
        _ = try footer.varint()
        _ = try footer.varint()
        let index = try block(in: bytes, offset: footer.varint(), length: footer.varint())
        return try entries(index).flatMap { handle in
            var cursor = ByteCursor(handle)
            return try entries(block(in: bytes, offset: cursor.varint(), length: cursor.varint()))
        }
    }

    private static func block(in bytes: [UInt8], offset: Int, length: Int) throws -> [UInt8] {
        guard offset >= 0, length >= 0, offset < bytes.count, length < bytes.count - offset else { throw ReadError.truncated }
        let content = bytes[offset..<(offset + length)]
        switch bytes[offset + length] {
        case 0: return Array(content)
        case 1: return try snappy(content)
        default: throw ReadError.unsupportedCompression
        }
    }

    private static func entries(_ block: [UInt8]) throws -> [ArraySlice<UInt8>] {
        guard block.count >= 4 else { throw ReadError.truncated }
        var trailer = ByteCursor(block[(block.count - 4)...])
        let restarts = try trailer.littleEndian(4)
        guard restarts <= (block.count - 4) / 4 else { throw ReadError.damaged }
        var cursor = ByteCursor(block[..<(block.count - 4 - restarts * 4)])
        var values: [ArraySlice<UInt8>] = []
        while !cursor.isAtEnd {
            _ = try cursor.varint()
            let keyLength = try cursor.varint()
            let valueLength = try cursor.varint()
            _ = try cursor.take(keyLength)
            values.append(try cursor.take(valueLength))
        }
        return values
    }
}

/// A bounds-checked reader over a byte slice.
struct ByteCursor {
    private let bytes: ArraySlice<UInt8>
    private(set) var index: Int

    init(_ bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        index = bytes.startIndex
    }

    var isAtEnd: Bool { index >= bytes.endIndex }
    var peek: UInt8? { isAtEnd ? nil : bytes[index] }
    var rest: ArraySlice<UInt8> { bytes[index...] }

    mutating func byte() throws -> UInt8 {
        guard !isAtEnd else { throw ChromiumStorageReader.ReadError.truncated }
        defer { index += 1 }
        return bytes[index]
    }

    mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.endIndex - index else { throw ChromiumStorageReader.ReadError.truncated }
        defer { index += count }
        return bytes[index..<(index + count)]
    }

    mutating func littleEndian(_ count: Int) throws -> Int {
        var result = 0
        for (position, byte) in try take(count).enumerated() { result |= Int(byte) << (position * 8) }
        return result
    }

    mutating func varint() throws -> Int {
        var result: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 63, by: 7) {
            let byte = try byte()
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return Int(result) }
        }
        throw ChromiumStorageReader.ReadError.damaged
    }
}
