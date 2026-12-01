import Foundation
import FiliconDomain
import FiliconProviderKit

enum ProviderModelListCheck: Equatable, Sendable {
    case loaded(Int)
    case credentialIssue(ProviderCredentialIssue)
    case timedOut
    case unavailable
    case credentialsChanged

    var message: String {
        switch self {
        case .loaded(let count): l10n("Model list loaded (\(count))")
        case .credentialIssue(let issue): FiliconLocalization.message(issue.message)
        case .timedOut: ProviderCatalogPresentation.timeoutMessage
        case .unavailable: l10n("Could not load the model list. Check the saved key and connection, then retry.")
        case .credentialsChanged: l10n("The saved key changed. Check the model list again.")
        }
    }
}

enum ProviderCatalogPresentation {
    static var timeoutMessage: String {
        l10n("The model catalog did not respond. Check Keychain access and your connection, then retry.")
    }

    static func statusLabel(
        source: ProviderCatalogSource?,
        isStale: Bool,
        error: String?
    ) -> String {
        if let error, !error.isEmpty {
            if source == .builtInFallback { return l10n("Built-in fallback — \(error)") }
            return isStale ? "Stale catalog — \(error)" : "Catalog error — \(error)"
        }
        if isStale { return l10n("Stale catalog") }
        switch source {
        case .dynamic: return l10n("Live provider catalog")
        case .builtIn: return l10n("Built-in catalog")
        case .builtInFallback: return l10n("Built-in fallback")
        case nil: return l10n("Catalog not loaded")
        }
    }

    static func modelLabel(_ model: AIModel) -> String {
        var details: [String] = []
        if let context = model.contextWindow { details.append("\(formatTokens(context)) context") }
        if let output = model.maximumOutputTokens { details.append("\(formatTokens(output)) max output") }
        let inputs = model.capabilities.inputModalities.subtracting([.text, .tools]).map(\.rawValue).sorted()
        if !inputs.isEmpty { details.append(inputs.joined(separator: ", ")) }
        if model.capabilities.inputModalities.contains(.tools) { details.append("tools") }
        if model.isDeprecated { details.append("deprecated") }
        return details.isEmpty ? model.displayName : "\(model.displayName) · \(details.joined(separator: " · "))"
    }

    static func reasoningEfforts(for model: AIModel?) -> [ReasoningEffort] {
        let supported = model?.capabilities.reasoningEfforts ?? [.disabled]
        return ReasoningEffort.allCases.filter(supported.contains)
    }

    static func reasoningLabel(_ effort: ReasoningEffort) -> String {
        switch effort {
        case .disabled: l10n("Reasoning level: model default")
        case .minimal: l10n("Reasoning level: minimal")
        case .low: l10n("Reasoning level: low")
        case .medium: l10n("Reasoning level: medium")
        case .high: l10n("Reasoning level: high")
        case .xhigh: l10n("Reasoning level: extra high")
        case .max: l10n("Reasoning level: maximum")
        }
    }

    static func validationError(
        conversation: Conversation,
        models: [AIModel],
        catalogProviderID: ProviderID?,
        catalogConversationID: UUID?,
        loading: Bool
    ) -> String? {
        guard !loading else { return l10n("Wait for the model catalog to finish loading before sending.") }
        guard catalogProviderID == conversation.providerID, catalogConversationID == conversation.id else {
            return l10n("Refresh the model catalog for this conversation before sending.")
        }
        guard let model = models.first(where: { $0.id == conversation.modelID }) else {
            return l10n("Model \(conversation.modelID.rawValue) is not available in the current provider catalog. Choose an available model.")
        }
        guard model.capabilities.supports(conversation.reasoningEffort) else {
            return l10n("Model \(model.displayName) does not support reasoning effort \(conversation.reasoningEffort.rawValue). Choose a supported effort.")
        }
        return nil
    }

    private static func formatTokens(_ value: Int) -> String {
        if value >= 1_000_000, value.isMultiple(of: 1_000_000) { return l10n("\(value / 1_000_000)M") }
        if value >= 1_000, value.isMultiple(of: 1_000) { return l10n("\(value / 1_000)K") }
        return value.formatted()
    }
}
