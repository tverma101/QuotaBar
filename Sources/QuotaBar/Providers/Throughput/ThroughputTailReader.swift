import Foundation

/// Reads only the newest complete lines of a transcript file.
///
/// TPS needs recent turns, not history. Reading a bounded tail keeps a measurement pass proportional
/// to recency instead of corpus size: a multi-gigabyte rollout costs the same as a small one, and an
/// idle log costs one `stat`. Two boundaries are deliberate:
///
/// - When the read starts mid-file, the first partial line is discarded. A line's leading bytes may
///   belong to an older record that the tail cut in half.
/// - The final line is delivered only when the file ends with a newline. A writer caught halfway
///   through a JSON object must not make the parser interpret a truncated record.
enum ThroughputTailReader {
    struct Result: Equatable, Sendable {
        var bytesRead: Int
        var completeLineCount: Int
        var skippedLeadingFragment: Bool
    }

    static func forEachLine(
        at url: URL,
        maximumBytes: Int,
        _ body: (Data.SubSequence) -> Void
    ) -> Result? {
        guard maximumBytes > 0 else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let end: UInt64
        do {
            end = try handle.seekToEnd()
        } catch {
            return nil
        }
        let start = end > UInt64(maximumBytes) ? end - UInt64(maximumBytes) : 0
        do {
            try handle.seek(toOffset: start)
        } catch {
            return nil
        }

        var data = Data()
        let maximumRead = Int(end - start)
        data.reserveCapacity(maximumRead)
        do {
            while data.count < maximumRead {
                let remaining = maximumRead - data.count
                guard let chunk = try handle.read(upToCount: min(256 * 1024, remaining)),
                      !chunk.isEmpty
                else { break }
                data.append(chunk)
            }
        } catch {
            return nil
        }
        if data.count > maximumRead {
            data = Data(data.prefix(maximumRead))
        }
        guard !data.isEmpty else {
            return Result(bytesRead: 0, completeLineCount: 0, skippedLeadingFragment: false)
        }

        var segmentStart = data.startIndex
        var skippedLeadingFragment = false
        if start > 0 {
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else {
                return Result(
                    bytesRead: data.count,
                    completeLineCount: 0,
                    skippedLeadingFragment: true
                )
            }
            segmentStart = data.index(after: newline)
            skippedLeadingFragment = true
        }

        var completeLineCount = 0
        while segmentStart < data.endIndex,
              let newline = data[segmentStart...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = data[segmentStart..<newline]
            if !line.isEmpty {
                autoreleasepool {
                    body(line)
                }
                completeLineCount += 1
            }
            segmentStart = data.index(after: newline)
        }

        // Bytes after the last newline are a record still being written. They are intentionally
        // dropped: the next pass will read the completed record from its beginning.
        return Result(
            bytesRead: data.count,
            completeLineCount: completeLineCount,
            skippedLeadingFragment: skippedLeadingFragment
        )
    }
}
