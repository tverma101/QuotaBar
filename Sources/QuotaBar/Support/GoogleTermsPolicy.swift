import Foundation

/// Build-time policy for Google-owned services.
///
/// Google's Antigravity Additional Terms (§6) and the Antigravity and Gemini CLI FAQs forbid using
/// Antigravity logins inside third-party software, bypassing its runtime, and sharing or pooling
/// accounts across people. Breaking them can suspend the user's Antigravity access. They allow running
/// the unmodified CLI through its supported interfaces, including headless mode.
/// Public QuotaBar builds never reuse a login or call Google's internal endpoints.
/// They read the token history Antigravity already wrote to local disk, plus one official command:
/// the user's own `agy usage --json` (Antigravity CLI 1.5.22+), the read-only limits report Google
/// ships for this purpose. QuotaBar launches it as-is and never reads, copies, or refreshes its login.
/// For extra accounts it runs the same command in a folder the user registered and signed in to.
///
/// Private Google access is unavailable in the public repository.
#if QUOTABAR_GOOGLE_PRIVATE_ACCESS
#error("Private Google access is unavailable in this public repository.")
#endif

enum GoogleTermsPolicy {
    static let allowsPrivateGoogleAccess = false
}
