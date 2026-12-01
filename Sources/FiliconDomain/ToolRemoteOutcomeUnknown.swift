import Foundation

/// Raised by a trusted tool when an interrupted remote action may have run.
/// The message is fixed so remote-provided text cannot masquerade as this signal.
public struct ToolRemoteOutcomeUnknown: LocalizedError, Sendable, Equatable {
    public let finalStateUnsaved: Bool
    public init(finalStateUnsaved: Bool = false) { self.finalStateUnsaved = finalStateUnsaved }

    public var errorDescription: String? {
        "A remote tool's outcome is unknown. It may still be running; check before retrying."
    }
}
