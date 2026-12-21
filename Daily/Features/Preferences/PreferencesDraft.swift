import DailyAPI
import Foundation

/// Everything the preference editor lets a reader change, as one value.
///
/// The screen this replaces kept these as nine separate `@Published`
/// properties on an `ObservableObject`, plus two more, `contentStyle` and
/// `expertiseLevel`, that lived in the view and were folded in only at save
/// time. There was no saved copy to compare against, so "has the reader
/// changed anything" was unanswerable, and Cancel worked only because
/// destroying the `@StateObject` happened to throw the edits away.
///
/// One `Equatable` value makes `draft != saved` the whole answer, and lets a
/// failed save keep the reader's edits instead of discarding them.
nonisolated struct PreferencesDraft: Equatable, Sendable {
    var topics: [String] = []
    var currentInterests: [String] = []
    var utilityPriorities: [String] = []
    var locations: [String] = []
    var exclusions: [String] = []
    var lifeContext: String = ""
    var contentDepth: ContentDepth = .balanced
    var expertise: Expertise = .intermediate
    var tonePreferences: [String] = ["neutral"]
    /// The raw prompt behind the Advanced disclosure, on the legacy path only.
    var promptText: String = ""
    /// Non-lexical reader rules the reader has removed but not yet applied.
    var removedPolicyIDs: Set<String> = []

    enum ContentDepth: String, CaseIterable, Equatable, Sendable {
        case breaking, balanced, deep

        var label: String {
            switch self {
            case .breaking: return "Breaking"
            case .balanced: return "Balanced"
            case .deep: return "Deep"
            }
        }
    }

    enum Expertise: String, CaseIterable, Equatable, Sendable {
        case casual, intermediate, expert

        var label: String {
            switch self {
            case .casual: return "Casual"
            case .intermediate: return "Intermediate"
            case .expert: return "Expert"
            }
        }
    }

    static let utilityPriorityOptions = [
        "Career", "Investing", "Health", "Family", "Local", "Learning",
    ]
}

// MARK: - Editing

nonisolated extension PreferencesDraft {
    /// Append a trimmed, deduplicated entry. Returns false when there was
    /// nothing to add, so the caller knows whether to clear its text field.
    @discardableResult
    mutating func add(_ raw: String, to list: WritableKeyPath<PreferencesDraft, [String]>) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !self[keyPath: list].contains(trimmed) else { return false }
        self[keyPath: list].append(trimmed)
        return true
    }

    mutating func remove(_ value: String, from list: WritableKeyPath<PreferencesDraft, [String]>) {
        self[keyPath: list].removeAll { $0 == value }
    }

    mutating func toggleUtilityPriority(_ option: String) {
        if let index = utilityPriorities.firstIndex(of: option) {
            utilityPriorities.remove(at: index)
        } else {
            utilityPriorities.append(option)
        }
    }
}

// MARK: - The prompt the legacy path sends

nonisolated extension PreferencesDraft {
    /// The `ai_profile` string composed from the structured controls.
    ///
    /// This was `composePromptFromStructuredInputs()` in the view, which
    /// mutated the view model as a side effect and read two of its inputs from
    /// `@State` the view model could not see. As a pure computed property it
    /// is directly testable and cannot disagree with what the controls show.
    var composedPrompt: String {
        var parts: [String] = []
        if !topics.isEmpty { parts.append("Interested in: \(topics.joined(separator: ", "))") }
        if !currentInterests.isEmpty {
            parts.append("Current focus: \(currentInterests.joined(separator: ", "))")
        }
        if !utilityPriorities.isEmpty {
            parts.append("This matters to my life: \(utilityPriorities.joined(separator: ", "))")
        }
        if !locations.isEmpty {
            parts.append("Location relevance: \(locations.joined(separator: ", "))")
        }
        parts.append("Content preference: \(contentDepth.label)")
        parts.append("Expertise level: \(expertise.label)")
        if !exclusions.isEmpty { parts.append("Exclude: \(exclusions.joined(separator: ", "))") }
        let context = lifeContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !context.isEmpty { parts.append("Context: \(context)") }
        return parts.joined(separator: ". ") + "."
    }

    /// What to send as `ai_profile`: the reader's own words when they opened
    /// Advanced and edited them, the composed summary otherwise.
    func outgoingPrompt(advancedIsOpen: Bool) -> String {
        advancedIsOpen && !promptText.isEmpty ? promptText : composedPrompt
    }
}

// MARK: - Loaded state

/// A reader rule that is not a plain phrase match, shown so it can be removed.
nonisolated struct ReaderRule: Equatable, Identifiable, Sendable {
    let id: String
    let kind: String
    let value: String
}

/// The parts of the reader envelope this screen displays or needs to save.
nonisolated struct ReaderSnapshot: Equatable, Sendable {
    var needsReview: Bool
    var rules: [ReaderRule]
}

nonisolated struct PinnedEntity: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
}

nonisolated struct TopicSuggestion: Equatable, Identifiable, Sendable {
    let id: String
    let topic: String
}

/// One load of everything the screen shows.
nonisolated struct PreferencesSnapshot: Equatable, Sendable {
    var draft: PreferencesDraft
    /// Non-nil when the versioned reader model is serving this account, which
    /// also decides which of the two write paths Apply takes.
    var reader: ReaderSnapshot?
    var pins: [PinnedEntity] = []
    var suggestions: [TopicSuggestion] = []
}

// MARK: - Errors

/// What the screen can show a reader, as a closed set.
///
/// The screen this replaces did `errorMessage = error.localizedDescription`,
/// and on the legacy path that description was the raw HTTP response body,
/// because `BackendService` packs the body into `NSLocalizedDescriptionKey`.
/// A reader signed out mid-session was shown `{"detail":"Missing token"}`.
/// Mapping at the boundary means the reducer branches on meaning and the view
/// renders a sentence.
nonisolated enum PreferencesError: Error, Equatable, Sendable {
    /// 401, or the account changed under an in-flight request.
    case sessionExpired
    /// 409. Someone else moved the reader revision.
    case conflict
    /// 422, carrying the first field the server named.
    case invalidField(name: String, message: String)
    /// Anything else, already reduced to one sentence.
    case message(String)

    var displayText: String {
        switch self {
        case .sessionExpired:
            return "Your session expired. Sign in again to save these changes."
        case .conflict:
            return "Your preferences changed somewhere else. Reload and try again."
        case let .invalidField(name, message):
            return "\(name): \(message)"
        case let .message(text):
            return text
        }
    }

    /// Reduce anything the two write paths can throw into the closed set.
    static func from(_ error: any Error) -> PreferencesError {
        if let error = error as? PreferencesError { return error }

        if let error = error as? DailyAPIError {
            switch error {
            case .unauthorized:
                return .sessionExpired
            case .conflict:
                return .conflict
            case let .validation(fields):
                guard let first = fields.first else {
                    return .message("That request was not valid.")
                }
                return .invalidField(name: first.field, message: first.message)
            case let .temporarilyUnavailable(_, detail):
                return .message(detail)
            case let .undocumented(statusCode):
                return .message("Unexpected response from the server (\(statusCode)).")
            }
        }

        if let error = error as? ReaderClientError {
            switch error {
            case .authenticationRequired: return .sessionExpired
            case .conflict: return .conflict
            default: return .message(error.errorDescription ?? "Something went wrong.")
            }
        }

        // `BackendService` still throws `NSError` with the HTTP status as its
        // code for the endpoints that are not on the generated client yet.
        let nsError = error as NSError
        if nsError.domain == "BackendService" {
            switch nsError.code {
            case 401, 403: return .sessionExpired
            case 409: return .conflict
            default: return .message("Something went wrong. Try again.")
            }
        }
        return .message("Something went wrong. Try again.")
    }
}
