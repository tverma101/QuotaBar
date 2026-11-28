import Foundation

/// Little-endian writer for QuotaBar's own local cache files. These bytes never leave the Mac and are
/// only read back by `LocalBinaryReader`, so the layout is whatever each cache writes, in order.
struct LocalBinaryWriter {
    private(set) var bytes: [UInt8] = []

    init(reservingCapacity capacity: Int = 0) {
        bytes.reserveCapacity(capacity)
    }

    mutating func u8(_ value: UInt8) { bytes.append(value) }
    mutating func bool(_ value: Bool) { bytes.append(value ? 1 : 0) }
    mutating func u32(_ value: UInt32) { fixed(value.littleEndian) }
    mutating func u64(_ value: UInt64) { fixed(value.littleEndian) }
    mutating func i64(_ value: Int64) { u64(UInt64(bitPattern: value)) }
    mutating func f64(_ value: Double) { u64(value.bitPattern) }
    mutating func date(_ value: Date) { f64(value.timeIntervalSinceReferenceDate) }

    /// Unsigned LEB128: token counts are small, so most take one to three bytes instead of eight.
    mutating func varint(_ value: UInt64) {
        var remaining = value
        while remaining >= 0x80 {
            bytes.append(UInt8(truncatingIfNeeded: remaining) | 0x80)
            remaining >>= 7
        }
        bytes.append(UInt8(remaining))
    }

    /// Zigzag LEB128, so a negative value stays exact instead of costing ten bytes.
    mutating func signedVarint(_ value: Int) {
        let wide = Int64(value)
        varint(UInt64(bitPattern: (wide << 1) ^ (wide >> 63)))
    }

    mutating func string(_ value: String) {
        var value = value
        value.withUTF8 { utf8 in
            varint(UInt64(utf8.count))
            bytes.append(contentsOf: utf8)
        }
    }

    mutating func append(_ other: LocalBinaryWriter) {
        bytes.append(contentsOf: other.bytes)
    }

    /// Seals the bytes written so far; `LocalBinaryReader(checksummed:)` verifies and strips it.
    mutating func appendChecksum() {
        u64(bytes.withUnsafeBytes { LocalBinaryChecksum.of($0) })
    }

    var data: Data { Data(bytes) }

    private mutating func fixed<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
    }
}

/// Bounds-checked reader for `LocalBinaryWriter` bytes. Every read returns nil instead of trapping
/// when the bytes run out or a value is out of range, so a torn or foreign file decodes to nothing.
struct LocalBinaryReader {
    private let bytes: [UInt8]
    private var offset = 0
    private let end: Int

    init(_ data: Data) {
        bytes = [UInt8](data)
        end = bytes.count
    }

    /// Reads bytes sealed by `appendChecksum()`; nil when the checksum does not match.
    init?(checksummed data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return nil }
        let end = bytes.count - 8
        let matches = bytes.withUnsafeBytes { raw in
            UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: end, as: UInt64.self))
                == LocalBinaryChecksum.of(UnsafeRawBufferPointer(rebasing: raw[..<end]))
        }
        guard matches else { return nil }
        self.bytes = bytes
        self.end = end
    }

    var isAtEnd: Bool { offset == end }

    mutating func u8() -> UInt8? {
        guard offset < end else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func bool() -> Bool? {
        switch u8() {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    mutating func u32() -> UInt32? { fixed(UInt32.self) }
    mutating func u64() -> UInt64? { fixed(UInt64.self) }
    mutating func i64() -> Int64? { u64().map { Int64(bitPattern: $0) } }
    mutating func f64() -> Double? { u64().map { Double(bitPattern: $0) } }
    mutating func date() -> Date? { f64().map { Date(timeIntervalSinceReferenceDate: $0) } }

    mutating func varint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < end {
            let byte = bytes[offset]
            offset += 1
            // The tenth byte may only carry the top bit of a 64-bit value.
            guard shift < 63 || byte <= 1 else { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return result }
            shift += 7
        }
        return nil
    }

    mutating func signedVarint() -> Int? {
        guard let raw = varint() else { return nil }
        return Int(Int64(bitPattern: (raw >> 1) ^ (0 &- (raw & 1))))
    }

    /// A count that must still fit in the remaining bytes (each counted element takes at least one
    /// byte), so a damaged count can never reserve a huge allocation.
    mutating func count() -> Int? {
        guard let value = varint(), value <= UInt64(end - offset) else { return nil }
        return Int(value)
    }

    mutating func string() -> String? {
        guard let length = count() else { return nil }
        let start = offset
        offset += length
        return bytes.withUnsafeBufferPointer { buffer in
            String(decoding: UnsafeBufferPointer(rebasing: buffer[start..<(start + length)]), as: UTF8.self)
        }
    }

    private mutating func fixed<T: FixedWidthInteger>(_: T.Type) -> T? {
        let size = MemoryLayout<T>.size
        guard end - offset >= size else { return nil }
        let value = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        offset += size
        return T(littleEndian: value)
    }
}

/// A fast word-at-a-time hash that rejects torn or damaged cache files. It is not cryptographic:
/// these files are written and read only by this user's own QuotaBar.
enum LocalBinaryChecksum {
    static func of(_ raw: UnsafeRawBufferPointer) -> UInt64 {
        var hash: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(raw.count)
        var index = 0
        while index + 8 <= raw.count {
            let word = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: index, as: UInt64.self))
            hash = (hash ^ word) &* 0xFF51_AFD7_ED55_8CCD
            hash ^= hash >> 33
            index += 8
        }
        var tail: UInt64 = 0
        var shift: UInt64 = 0
        while index < raw.count {
            tail |= UInt64(raw[index]) << shift
            shift += 8
            index += 1
        }
        hash = (hash ^ tail) &* 0xC4CE_B9FE_1A85_EC53
        return hash ^ (hash >> 29)
    }
}
