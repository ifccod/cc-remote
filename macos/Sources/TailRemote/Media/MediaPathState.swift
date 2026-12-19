import Foundation

enum MediaPathState: String, Sendable {
    case tailscaleSignaling = "tailscale-signaling"
    case directProbing = "direct-probing"
    case directConnected = "direct-connected"
    case directTimeout = "direct-timeout"
    case directCancelled = "direct-cancelled"
    case directCredentialsInvalid = "direct-credentials-invalid"
    case tailscaleFallback = "tailscale-fallback"

    static func sessionState(direct: Bool, networkPath: String?) -> Self {
        if direct { return .directConnected }
        if networkPath == "direct" { return .directConnected }
        if networkPath?.hasPrefix("relay:") == true { return .tailscaleFallback }
        return .tailscaleSignaling
    }
}

struct MediaPathAttempt {
    private(set) var state: MediaPathState = .tailscaleSignaling

    mutating func beginDirect() { state = .directProbing }
    mutating func connected() { state = .directConnected }
    mutating func timeout() { state = .directTimeout }
    mutating func cancelled() { state = .directCancelled }
    mutating func credentialsInvalid() { state = .directCredentialsInvalid }
    mutating func fallbackToTailscale() { state = .tailscaleFallback }
}

