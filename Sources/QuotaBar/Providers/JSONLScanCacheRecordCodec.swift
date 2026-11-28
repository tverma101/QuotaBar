import Foundation

/// An item type whose scan-cache records use QuotaBar's compact binary layout.
///
/// Every background pass runs in a fresh scan-worker process, so it re-reads each cached record in
/// the history window from disk. Property-list decoding spent most of that time building and walking
/// a plist object tree; the binary layout is a flat sequence of fields. Item types that do not adopt
/// this protocol, and records written before it existed, keep reading through the property list.
protocol JSONLScanCacheBinaryItem: Codable, Sendable {
    /// Names the written fields. Change it whenever they change, so older bytes are rejected (and
    /// the source file reparsed) instead of decoding into the wrong fields.
    static var binaryLayout: UInt32 { get }
    func write(to writer: inout JSONLScanCacheItemWriter)
    init?(from reader: inout JSONLScanCacheItemReader)
}

/// Writes one record's items. `shared` stores a repeated string (a model name) once per record.
struct JSONLScanCacheItemWriter {
    var out = LocalBinaryWriter()
    fileprivate private(set) var table: [String] = []
    private var tableIndex: [String: Int] = [:]

    mutating func shared(_ value: String) {
        if let index = tableIndex[value] {
            out.varint(UInt64(index))
            return
        }
        tableIndex[value] = table.count
        out.varint(UInt64(table.count))
        table.append(value)
    }
}

struct JSONLScanCacheItemReader {
    var input: LocalBinaryReader
    fileprivate var table: [String] = []

    mutating func shared() -> String? {
        guard let index = input.varint(), index < UInt64(table.count) else { return nil }
        return table[Int(index)]
    }
}

enum JSONLScanCacheRecordCodec {
    /// "QBSR" — distinct from a binary plist's "bplist00" header.
    static let magic: UInt32 = 0x5253_4251
    static let version: UInt8 = 1

    static func usesBinaryLayout<Item>(_: Item.Type) -> Bool {
        Item.self is any JSONLScanCacheBinaryItem.Type
    }

    static func encode<Item: Codable & Sendable>(
        _ record: JSONLScanCacheRecord<Item>,
        plistEncoder: PropertyListEncoder
    ) throws -> Data {
        guard let layout = Item.self as? any JSONLScanCacheBinaryItem.Type,
              let data = encodeBinary(layout, record: record)
        else { return try plistEncoder.encode(record) }
        return data
    }

    /// The decoded record, and whether it was still a property list (an upgrade candidate).
    static func decode<Item: Codable & Sendable>(
        _ data: Data,
        as _: Item.Type,
        plistDecoder: PropertyListDecoder
    ) -> (record: JSONLScanCacheRecord<Item>, isPropertyList: Bool)? {
        guard hasBinaryHeader(data) else {
            guard let record = try? plistDecoder.decode(JSONLScanCacheRecord<Item>.self, from: data) else { return nil }
            return (record, true)
        }
        guard let layout = Item.self as? any JSONLScanCacheBinaryItem.Type,
              let record: JSONLScanCacheRecord<Item> = decodeBinary(layout, data: data)
        else { return nil }
        return (record, false)
    }

    static func hasBinaryHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) } == magic
    }

    private static func encodeBinary<Layout: JSONLScanCacheBinaryItem, Item>(
        _: Layout.Type,
        record: JSONLScanCacheRecord<Item>
    ) -> Data? {
        // `Layout` is `Item` opened from its existential metatype. An array `as?` cast between them
        // can copy element by element; the identity check makes the reinterpretation exact and O(1).
        guard Item.self == Layout.self else { return nil }
        let items = unsafeBitCast(record.items, to: [Layout].self)
        var body = JSONLScanCacheItemWriter()
        for item in items { item.write(to: &body) }

        var out = LocalBinaryWriter(reservingCapacity: body.out.bytes.count + record.path.utf8.count + 64)
        out.u32(magic)
        out.u8(version)
        out.u32(Layout.binaryLayout)
        out.string(record.path)
        out.i64(Int64(record.size))
        out.date(record.mtime)
        out.bool(record.attributeMtime != nil)
        if let attributeMtime = record.attributeMtime { out.date(attributeMtime) }
        out.varint(UInt64(body.table.count))
        for value in body.table { out.string(value) }
        out.varint(UInt64(items.count))
        out.append(body.out)
        out.appendChecksum()
        return out.data
    }

    private static func decodeBinary<Layout: JSONLScanCacheBinaryItem, Item>(
        _: Layout.Type,
        data: Data
    ) -> JSONLScanCacheRecord<Item>? {
        guard Item.self == Layout.self,
              var input = LocalBinaryReader(checksummed: data),
              input.u32() == magic,
              input.u8() == version,
              input.u32() == Layout.binaryLayout,
              let path = input.string(),
              let size = input.i64(),
              let mtime = input.date(),
              let hasAttributeMtime = input.bool()
        else { return nil }
        var attributeMtime: Date?
        if hasAttributeMtime {
            guard let value = input.date() else { return nil }
            attributeMtime = value
        }
        guard let tableCount = input.count() else { return nil }
        var table: [String] = []
        table.reserveCapacity(tableCount)
        for _ in 0..<tableCount {
            guard let value = input.string() else { return nil }
            table.append(value)
        }
        guard let itemCount = input.count() else { return nil }
        var reader = JSONLScanCacheItemReader(input: input, table: table)
        var items: [Layout] = []
        items.reserveCapacity(itemCount)
        for _ in 0..<itemCount {
            guard let item = Layout(from: &reader) else { return nil }
            items.append(item)
        }
        guard reader.input.isAtEnd else { return nil }
        return JSONLScanCacheRecord(
            path: path,
            size: Int(size),
            mtime: mtime,
            attributeMtime: attributeMtime,
            items: unsafeBitCast(items, to: [Item].self)
        )
    }
}
