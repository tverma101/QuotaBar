import Foundation

/// Build-time policy for Google-owned services.
///
/// Google's Antigravity Additional Terms (§6) and the Antigravity and Gemini CLI FAQs treat
/// third-party software that accesses those services — reusing their OAuth login, calling their
/// internal endpoints, wrapping `agy`, or presenting itself as the Antigravity client — as a breach
/// that can suspend the user's Google account. Public QuotaBar builds therefore never do any of that.
/// They read the token history Antigravity already wrote to local disk, plus one official command:
/// the user's own `agy usage --json` (Antigravity CLI 1.5.22+), the read-only limits report Google
/// ships for this purpose. QuotaBar launches it as-is and never reads, copies, or refreshes its login.
///
/// Private Google access is unavailable in the public repository.
#if QUOTABAR_GOOGLE_PRIVATE_ACCESS
#error("Private Google access is unavailable in this public repository.")
#endif

enum GoogleTermsPolicy {
    static let allowsPrivateGoogleAccess = false
}
