import XCTest
@testable import QuotaBar

/// The never-log-secrets regression guard. Each case mirrors a Rust test from
/// `src-tauri/src/plugin_engine/host_api.rs` / `src-tauri/src/config.rs`, ported verbatim where a
/// vector exists, so a subtle regex divergence (leak or over-redaction) trips here.
final class LogRedactionTests: XCTestCase {
    // MARK: - redactValue

    func testRedactValueShortIsFullyRedacted() {
        XCTAssertEqual(LogRedaction.redactValue("short"), "[REDACTED]")
        // Exactly 12 characters is still fully redacted (boundary: <= 12).
        XCTAssertEqual(LogRedaction.redactValue("abcdefghijkl"), "[REDACTED]")
    }

    func testRedactValueLongMasksEnds() {
        // 13 characters: first4...last4. Mirrors the Rust `sk-1...cdef` vector.
        XCTAssertEqual(LogRedaction.redactValue("sk-1234567890abcdef"), "sk-1...cdef")
        XCTAssertEqual(LogRedaction.redactValue("abcdefghijklm"), "abcd...jklm")
    }

    // MARK: - redactURL

    func testRedactURLSensitiveParamsOnly() {
        let url = "https://api.example.com/v1?api_key=sk-1234567890abcdef&other=value"
        let redacted = LogRedaction.redactURL(url)
        XCTAssertTrue(redacted.contains("api_key=sk-1...cdef"), redacted)
        XCTAssertTrue(redacted.contains("other=value"), redacted)
    }

    func testRedactURLUserParam() {
        let url = "https://cursor.com/api/usage?user=user_abcdefghijklmnopqrstuvwxyz&limit=10"
        let redacted = LogRedaction.redactURL(url)
        XCTAssertTrue(redacted.contains("user=user...wxyz"), redacted)
        XCTAssertTrue(redacted.contains("limit=10"), redacted)
    }

    func testRedactURLPreservesNonSensitiveParams() {
        let url = "https://api.example.com/v1?limit=10&offset=20"
        XCTAssertEqual(LogRedaction.redactURL(url), url)
    }

    func testRedactURLProfileArn() {
        let url = "https://q.us-east-1.amazonaws.com/getUsageLimits?profileArn=arn:aws:codewhisperer:us-east-1:000000000000:profile/FIXTURE12345&origin=AI_EDITOR"
        let redacted = LogRedaction.redactURL(url)
        XCTAssertFalse(redacted.contains("000000000000"), redacted)
        XCTAssertTrue(redacted.contains("origin=AI_EDITOR"), redacted)
    }

    func testRedactURLPreservesNameCaseAndSkipsEmptyValue() {
        let redacted = LogRedaction.redactURL("https://x.com/a?Api_Key=&Token=secretsecretsecret")
        XCTAssertTrue(redacted.contains("Api_Key="), redacted) // empty value left untouched
        XCTAssertTrue(redacted.contains("Token=secr...cret"), redacted) // name casing preserved
    }

    func testRedactURLNoQueryUnchanged() {
        XCTAssertEqual(LogRedaction.redactURL("https://api.example.com/v1"), "https://api.example.com/v1")
    }

    // MARK: - redactBody

    func testRedactBodyJWT() {
        let body = #"{"token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJmaXh0dXJlIn0.fixture_signature_not_valid"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"), redacted)
    }

    func testRedactBodyApiKeys() {
        let body = #"{"key": "sk-1234567890abcdefghij"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertTrue(redacted.contains("sk-1...ghij"), redacted)
    }

    func testRedactBodyDevinSession() {
        let body = #"metadata apiKey=devin-session-token$abcdefghijklmnopqrstuvwxyz123456"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("devin-session-token$abcdefghijklmnopqrstuvwxyz123456"), redacted)
        XCTAssertTrue(redacted.contains("devi...3456"), redacted)
    }

    func testRedactBodyJSONPassword() {
        let body = #"{"password": "supersecretpassword123"}"#
        XCTAssertFalse(LogRedaction.redactBody(body).contains("supersecretpassword123"))
    }

    func testRedactBodyUserIdAndEmail() {
        let body = #"{"user_id": "user-fixtureabcdefghijklmnop", "email": "qa1@example.com"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("user-fixtureabcdefghijklmnop"), redacted)
        XCTAssertFalse(redacted.contains("qa1@example.com"), redacted)
        XCTAssertTrue(redacted.contains("user...mnop"), redacted)
        XCTAssertTrue(redacted.contains("qa1@....com"), redacted)
    }

    func testRedactBodyCamelCaseIds() {
        let body = #"{"userId": "user_abcdefghijklmnopqrstuvwxyz", "accountId": "acct_1234567890abcdef"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertTrue(redacted.contains("user...wxyz"), redacted)
        XCTAssertTrue(redacted.contains("acct...cdef"), redacted)
    }

    func testRedactBodyDevinOrgAndDisplayName() {
        let body = #"{"orgId":"org-0123456789abcdef0123456789abcdef","accountDisplayName":"qa1@example.com","devinInfo":{"org_id":"org-abcdef1234567890","account_display_name":"team@example.com"}}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("org-0123456789abcdef0123456789abcdef"), redacted)
        XCTAssertFalse(redacted.contains("team@example.com"), redacted)
        XCTAssertTrue(redacted.contains("org-...cdef"), redacted)
    }

    func testRedactBodyTeamIdPaymentIdAndPaths() {
        let body = #"{"teamId":"00000000-0000-4000-8000-000000000001","paymentId":"cus_fixture12345678","binaryPath":"/opt/homebrew/bin/bunx","homePath":"/Users/fixture-user/.claude"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("00000000-0000-4000-8000-000000000001"), redacted)
        XCTAssertFalse(redacted.contains("cus_fixture12345678"), redacted)
        XCTAssertFalse(redacted.contains("/opt/homebrew/bin/bunx"), redacted)
        XCTAssertFalse(redacted.contains("/Users/fixture-user/.claude"), redacted)
        XCTAssertTrue(redacted.contains("[PATH]"), redacted)
    }

    func testRedactBodyProfileArn() {
        let body = #"{"profileArn":"arn:aws:codewhisperer:us-east-1:000000000000:profile/FIXTURE12345","profile_arn":"arn:aws:codewhisperer:us-east-1:000000000000:profile/FIXTURE12345"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("000000000000"), redacted)
        XCTAssertTrue(redacted.contains("arn:...2345"), redacted)
    }

    func testRedactBodyLoginAndAnalyticsTrackingId() {
        let body = #"{"login":"fixture-user","analytics_tracking_id":"0123456789abcdef0123456789abcdef"}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("fixture-user"), redacted)
        XCTAssertFalse(redacted.contains("0123456789abcdef0123456789abcdef"), redacted)
        XCTAssertTrue(redacted.contains("[REDACTED]"), redacted)
        XCTAssertTrue(redacted.contains("0123...cdef"), redacted)
    }

    func testRedactBodyNameField() {
        let body = #"{"userStatus":{"name":"Fixture Bob","email":"qa1@example.com","planStatus":{}}}"#
        let redacted = LogRedaction.redactBody(body)
        XCTAssertFalse(redacted.contains("Fixture Bob"), redacted)
        XCTAssertFalse(redacted.contains("qa1@example.com"), redacted)
    }

    // MARK: - bodyPreview truncation

    func testBodyPreviewTruncatesWithByteCount() {
        let body = String(repeating: "a", count: 700)
        let preview = LogRedaction.bodyPreview(body)
        XCTAssertTrue(preview.hasSuffix("... (700 bytes total)"), preview)
        // Truncated content is at most the limit (500) characters before the marker.
        let beforeMarker = preview.replacingOccurrences(of: "... (700 bytes total)", with: "")
        XCTAssertLessThanOrEqual(beforeMarker.count, 500)
    }

    func testBodyPreviewShortReturnsRedactedWhole() {
        let body = #"{"plan":"pro"}"#
        XCTAssertEqual(LogRedaction.bodyPreview(body), body)
    }

    func testBodyPreviewRedactsBeforeTruncating() {
        // A secret straddling the cut must still be caught: redaction runs before truncation.
        let secret = "sk-1234567890abcdefghij"
        let body = String(repeating: "x", count: 490) + secret + String(repeating: "y", count: 200)
        let preview = LogRedaction.bodyPreview(body)
        XCTAssertFalse(preview.contains(secret), preview)
    }

    // MARK: - redactLogMessage

    func testRedactLogMessageJWTAndBareApiKey() {
        let msg = "token=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJmaXh0dXJlIn0.fixture_signature_not_valid key=sk-1234567890abcdef"
        let redacted = LogRedaction.redactLogMessage(msg)
        XCTAssertFalse(redacted.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"), redacted)
        XCTAssertFalse(redacted.contains("sk-1234567890abcdef"), redacted)
    }

    func testRedactLogMessageDevinSession() {
        let msg = "auth=devin-session-token$abcdefghijklmnopqrstuvwxyz123456"
        let redacted = LogRedaction.redactLogMessage(msg)
        XCTAssertFalse(redacted.contains("devin-session-token$abcdefghijklmnopqrstuvwxyz123456"), redacted)
        XCTAssertTrue(redacted.contains("devi...3456"), redacted)
    }

    func testRedactLogMessageAccountEqAndPaths() {
        let msg = "keychain read: service=Claude Code-credentials, account=fixture-user path=/opt/homebrew/bin/bunx home=/Users/fixture-user/.claude"
        let redacted = LogRedaction.redactLogMessage(msg)
        XCTAssertFalse(redacted.contains("account=fixture-user"), redacted)
        XCTAssertFalse(redacted.contains("/opt/homebrew/bin/bunx"), redacted)
        XCTAssertFalse(redacted.contains("/Users/fixture-user/.claude"), redacted)
        XCTAssertTrue(redacted.contains("account=[REDACTED]"), redacted)
        XCTAssertTrue(redacted.contains("[PATH]"), redacted)
    }
}
