import Foundation

/// What the app's Save button does.
enum ConfigEditor {
    enum Outcome: Equatable {
        case saved
        case cleared
    }

    /// Validates the fields, then stores them with a fresh credential generation, or clears the store when
    /// every field is blank. The generation lets the app and widget tell numbers fetched with these credentials
    /// apart from numbers fetched with earlier ones, without storing anything secret next to the numbers.
    static func save(oauthToken: String, sessionKey: String, organizationId: String,
                     store: CredentialStoring,
                     makeGeneration: () -> String = { UUID().uuidString }) throws -> Outcome {
        var config = try WidgetConfig.fromFields(oauthToken: oauthToken, sessionKey: sessionKey,
                                                 organizationId: organizationId)
        guard !config.isEmpty else {
            try store.delete()
            return .cleared
        }
        config.generation = makeGeneration()
        try store.save(config)
        return .saved
    }

    /// True when the fields say something other than what's saved, ignoring the spaces Save would trim.
    static func hasUnsavedChanges(oauthToken: String, sessionKey: String, organizationId: String,
                                  saved: WidgetConfig?) -> Bool {
        oauthToken.trimmedNonEmpty != saved?.oauthToken?.trimmedNonEmpty
            || sessionKey.trimmedNonEmpty != saved?.sessionKey?.trimmedNonEmpty
            || organizationId.trimmedNonEmpty != saved?.organizationId?.trimmedNonEmpty
    }
}
