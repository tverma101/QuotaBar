import XCTest
@testable import QuotaBar

final class LocalAPIAccessPolicyTests: XCTestCase {
    private let port: UInt16 = 6736

    private func allowed(_ headers: String) -> Bool {
        LocalAPIAccessPolicy.allows("GET /v1/usage HTTP/1.1\r\n" + headers, port: port)
    }

    func testAllowsNativeAndLiteralLoopback() {
        for host in ["127.0.0.1:6736", "localhost", "LOCALHOST:6736", "[::1]:6736"] {
            XCTAssertTrue(allowed("Host: \(host)\r\nUser-Agent: curl"))
        }
        XCTAssertTrue(allowed("Host: 127.0.0.1:6736\r\nOrigin: http://localhost:3000"))
    }

    func testRejectsForeignMissingInvalidOrDuplicateHost() {
        for headers in [
            "User-Agent: curl",
            "Host: example.invalid:6736",
            "Host: localhost.example.invalid",
            "Host: localhost@evil.invalid",
            "Host: 127.0.0.1:9999",
            "Host: localhost:0",
            "Host: localhost:99999",
            "Host: localhost:6736/path",
            "Host : localhost:6736",
            "Host: localhost:6736\r\nhost: example.invalid"
        ] {
            XCTAssertFalse(allowed(headers), headers)
        }
    }

    func testRejectsForeignBrowserOriginsAndAmbiguousHeaders() {
        for header in [
            "Origin: https://example.invalid",
            "Origin: null",
            "Origin:",
            "Origin: http://localhost.evil.invalid",
            "Origin: http://127.0.0.1@evil.invalid",
            "Origin: http://[::1]:3000/path",
            "Origin: http://localhost:3000\r\nOrigin: https://example.invalid",
            "Sec-Fetch-Site: cross-site",
            "Sec-Fetch-Site: same-origin\r\nsec-fetch-site: cross-site",
            "Origin: http://localhost\nHost: localhost"
        ] {
            XCTAssertFalse(allowed("Host: localhost:6736\r\n" + header), header)
        }
    }
}
