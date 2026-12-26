import Foundation

/// Access policy for the zero-config *native* loopback API. A loopback bind alone
/// does not stop browser cross-origin requests or DNS rebinding.
enum LocalAPIAccessPolicy {
    private static let ows = CharacterSet(charactersIn: " \t")

    static func allows(_ head: String, port: UInt16) -> Bool {
        let lines = head.components(separatedBy: "\r\n")
        guard let request = lines.first, !request.isEmpty,
              !request.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }
        var securityHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { return false }
            let name = String(line[..<colon])
            let rawValue = String(line[line.index(after: colon)...])
            guard !name.isEmpty, name.utf8.allSatisfy({ (33...126).contains($0) }),
                  !rawValue.utf8.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else {
                return false
            }
            let key = name.lowercased()
            if ["host", "origin", "sec-fetch-site"].contains(key) {
                guard securityHeaders[key] == nil else { return false }
                securityHeaders[key] = rawValue.trimmingCharacters(in: ows)
            }
        }
        guard let host = securityHeaders["host"],
              isLoopbackAuthority(host, expectedPort: port) else { return false }
        if let site = securityHeaders["sec-fetch-site"], site.lowercased() == "cross-site" {
            return false
        }
        if let origin = securityHeaders["origin"] {
            let parts = origin.components(separatedBy: "://")
            guard parts.count == 2, ["http", "https"].contains(parts[0].lowercased()),
                  isLoopbackAuthority(parts[1], expectedPort: nil) else { return false }
        }
        return true
    }

    /// Exact literal hosts only; never resolve DNS or accept prefix/suffix matches,
    /// userinfo, paths, fragments or malformed/incorrect port numbers.
    private static func isLoopbackAuthority(_ value: String, expectedPort: UInt16?) -> Bool {
        let lower = value.lowercased()
        for host in ["127.0.0.1", "localhost", "[::1]"] {
            if lower == host { return true }
            let prefix = host + ":"
            guard lower.hasPrefix(prefix) else { continue }
            let rawPort = lower.dropFirst(prefix.count)
            guard !rawPort.isEmpty, rawPort.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = UInt16(rawPort), port > 0 else { return false }
            return expectedPort.map { $0 == port } ?? true
        }
        return false
    }
}
