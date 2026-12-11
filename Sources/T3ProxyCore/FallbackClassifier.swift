import Foundation

/// Decides from a local hub error whether no local credential can serve the request, so the peer may.
/// Fires only on: 503 with no usable auth, 429 with every credential cooling down, or a terminal
/// upstream sign-in error at any status. Anything else (upstream rate limits, overload) stays local.
public enum FallbackClassifier {
    public static let bodyLimit = 65536

    public static func shouldFallBack(status: Int, body: Data) -> Bool {
        let text = String(decoding: body.prefix(bodyLimit), as: UTF8.self)
        if text.contains("upstream_authentication_required") { return true }
        switch status {
        case 503: return text.contains("auth_unavailable") || text.contains("auth_not_found")
        case 429: return text.contains("model_cooldown") || text.contains("are cooling down")
        default: return false
        }
    }
}
