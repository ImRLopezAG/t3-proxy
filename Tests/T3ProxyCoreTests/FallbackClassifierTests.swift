import Foundation
import Testing
@testable import T3ProxyCore

/// Bodies recorded from CLIProxyAPI 8.1.19.
struct FallbackClassifierTests {
    static let messagesUnavailable = #"{"type":"error","error":{"type":"api_error","message":"auth_unavailable: no auth available (providers=claude, model=claude-opus-5-5; last upstream error: authentication_error: OAuth access token: [REDACTED]); check Claude auth/key session and cooldown state via /v0/management/auth-files"}}"#
    static let openAIUnavailable = #"{"error":{"message":"auth_unavailable: no auth available (providers=codex, model=m)","type":"server_error","code":"internal_server_error"}}"#
    static let openAINotFound = #"{"error":{"message":"auth_not_found: no auth found","type":"server_error","code":"internal_server_error"}}"#
    static let cooldown = #"{"error":{"code":"model_cooldown","message":"All credentials for model m are cooling down via provider p (last error: x)","model":"m","reset_time":"1m0s","reset_seconds":60,"provider":"p"}}"#
    static let messagesCooling = #"{"type":"error","error":{"type":"rate_limit_error","message":"All credentials for model m are cooling down via provider p"}}"#
    static let terminalAuth = #"{"error":{"message":"sign in again","type":"authentication_error","code":"upstream_authentication_required","retryable":false}}"#

    func fires(_ status: Int, _ body: String) -> Bool { FallbackClassifier.shouldFallBack(status: status, body: Data(body.utf8)) }

    @Test func noLocalCredentialTriggers() {
        #expect(fires(503, Self.messagesUnavailable))
        #expect(fires(503, Self.openAIUnavailable))
        #expect(fires(503, Self.openAINotFound))
    }
    @Test func allCredentialsCoolingDownTriggers() {
        #expect(fires(429, Self.cooldown))
        #expect(fires(429, Self.messagesCooling))
    }
    @Test func terminalAuthTriggersAtAnyStatus() {
        #expect(fires(401, Self.terminalAuth))
        #expect(fires(500, Self.terminalAuth))
    }
    @Test func unrelatedErrorsDoNotTrigger() {
        #expect(!fires(503, #"{"error":{"message":"upstream overloaded","type":"server_error"}}"#))
        #expect(!fires(429, #"{"type":"error","error":{"type":"rate_limit_error","message":"Number of request tokens has exceeded your per-minute rate limit"}}"#))
        for status in [400, 401, 500, 200] { #expect(!fires(status, Self.messagesUnavailable)); #expect(!fires(status, Self.cooldown)) }
    }
    @Test func onlyTheFirst64KBIsRead() {
        #expect(!fires(503, String(repeating: " ", count: 65536) + Self.messagesUnavailable))
    }
}
