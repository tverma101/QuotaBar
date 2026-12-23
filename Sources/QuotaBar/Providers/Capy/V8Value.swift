import Foundation

/// The parts of a structured-clone value that usage records need. V8 writes this format when a web app
/// saves an object to IndexedDB.
enum V8Value {
    case object([String: V8Value])
    case array([V8Value])
    case string(String)
    case number(Double)
    case other

    subscript(key: String) -> V8Value? {
        if case .object(let fields) = self { fields[key] } else { nil }
    }

    /// Array elements. V8 may also save an array as an object with index keys.
    var elements: [V8Value] {
        switch self {
        case .array(let items): items
        case .object(let fields): Array(fields.values)
        default: []
        }
    }

    var string: String? { if case .string(let text) = self { text } else { nil } }
    var number: Double? { if case .number(let value) = self { value } else { nil } }

    /// Unwraps Chromium's envelope and any compression. Nil means the value lives in a separate file.
    static func payload(of stored: ArraySlice<UInt8>) throws -> [UInt8]? {
        var cursor = ByteCursor(stored)
        guard try cursor.byte() == 0xFF else { throw ChromiumStorageReader.ReadError.damaged }
        let version = try cursor.varint()
        if version >= 17 {
            switch cursor.peek {
            case 1: return nil
            case 2:
                _ = try cursor.byte()
                return try payload(of: ChromiumStorageReader.snappy(cursor.rest)[...])
            case 0xFE: _ = try cursor.take(13)
            default: break
            }
        }
        // V8 writes its own version after Chromium's.
        if cursor.peek == 0xFF {
            _ = try cursor.byte()
            _ = try cursor.varint()
        }
        return Array(cursor.rest)
    }

    static func decode(_ payload: [UInt8]) throws -> V8Value {
        var decoder = Decoder(cursor: ByteCursor(payload[...]))
        return try decoder.value(depth: 0)
    }

    private struct Decoder {
        var cursor: ByteCursor
        var references: [V8Value] = []

        private static func latin1(_ bytes: ArraySlice<UInt8>) -> String {
            // Nearly all of it is plain ASCII, which needs no conversion.
            bytes.allSatisfy { $0 < 0x80 }
                ? String(decoding: bytes, as: UTF8.self) : String(decoding: bytes.map(UInt16.init), as: UTF16.self)
        }

        mutating func value(depth: Int) throws -> V8Value {
            guard depth < 200 else { throw ChromiumStorageReader.ReadError.damaged }
            let tag = try cursor.byte()
            switch tag {
            case 0: return try value(depth: depth)
            case UInt8(ascii: "\""): return .string(Self.latin1(try cursor.take(cursor.varint())))
            case UInt8(ascii: "S"): return .string(String(decoding: try cursor.take(cursor.varint()), as: UTF8.self))
            case UInt8(ascii: "c"):
                let bytes = Array(try cursor.take(cursor.varint()))
                return .string(String(decoding: stride(from: 0, to: bytes.count - 1, by: 2).map {
                    UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8
                }, as: UTF16.self))
            case UInt8(ascii: "I"):
                let raw = try cursor.varint()
                return .number(Double((raw >> 1) ^ -(raw & 1)))
            case UInt8(ascii: "U"): return .number(Double(try cursor.varint()))
            case UInt8(ascii: "N"): return .number(try double())
            case UInt8(ascii: "D"):
                _ = try double()
                return remember(.other)
            case UInt8(ascii: "T"), UInt8(ascii: "F"), UInt8(ascii: "0"), UInt8(ascii: "_"), UInt8(ascii: "-"):
                return .other
            case UInt8(ascii: "Z"):
                _ = try cursor.take(cursor.varint() >> 1)
                return .other
            case UInt8(ascii: "^"):
                let id = try cursor.varint()
                return references.indices.contains(id) ? references[id] : .other
            case UInt8(ascii: "o"):
                let slot = reserve()
                let fields = try pairs(until: UInt8(ascii: "{"), depth: depth)
                _ = try cursor.varint()
                return store(.object(fields), in: slot)
            case UInt8(ascii: "a"):
                _ = try cursor.varint()
                let slot = reserve()
                let fields = try pairs(until: UInt8(ascii: "@"), depth: depth)
                _ = try cursor.varint()
                _ = try cursor.varint()
                return store(.object(fields), in: slot)
            case UInt8(ascii: "A"):
                let count = try cursor.varint()
                let slot = reserve()
                var items: [V8Value] = []
                for _ in 0..<count { items.append(try value(depth: depth + 1)) }
                _ = try pairs(until: UInt8(ascii: "$"), depth: depth)
                _ = try cursor.varint()
                _ = try cursor.varint()
                return store(.array(items), in: slot)
            case UInt8(ascii: ";"):
                let slot = reserve()
                let fields = try pairs(until: UInt8(ascii: ":"), depth: depth)
                _ = try cursor.varint()
                return store(.object(fields), in: slot)
            case UInt8(ascii: "'"):
                let slot = reserve()
                var items: [V8Value] = []
                while cursor.peek != UInt8(ascii: ",") { items.append(try value(depth: depth + 1)) }
                _ = try cursor.byte()
                _ = try cursor.varint()
                return store(.array(items), in: slot)
            case UInt8(ascii: "B"):
                _ = try cursor.take(cursor.varint())
                _ = remember(.other)
                // A typed array follows its buffer: kind, offset, length, flags.
                if cursor.peek == UInt8(ascii: "V") {
                    _ = try cursor.take(2)
                    for _ in 0..<3 { _ = try cursor.varint() }
                    _ = remember(.other)
                }
                return .other
            default: throw ChromiumStorageReader.ReadError.damaged
            }
        }

        private mutating func pairs(until end: UInt8, depth: Int) throws -> [String: V8Value] {
            var fields: [String: V8Value] = [:]
            while cursor.peek != end {
                let key = try value(depth: depth + 1)
                let item = try value(depth: depth + 1)
                if let name = key.string ?? key.number.map({ String($0) }) { fields[name] = item }
            }
            _ = try cursor.byte()
            return fields
        }

        private mutating func double() throws -> Double {
            let bits = try cursor.take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return Double(bitPattern: bits)
        }

        /// References are numbered when an object starts, so its slot is taken before its contents.
        private mutating func reserve() -> Int {
            references.append(.other)
            return references.count - 1
        }

        private mutating func store(_ value: V8Value, in slot: Int) -> V8Value {
            references[slot] = value
            return value
        }

        private mutating func remember(_ value: V8Value) -> V8Value {
            store(value, in: reserve())
        }
    }
}
