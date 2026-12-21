import ComposableArchitecture
import DailyAPI
import Foundation

/// Everything the preference editor needs from the outside world.
///
/// This is the seam the screen it replaces did not have.
/// `NewsPersonalizationViewModel` reached for `BackendService.shared`,
/// `AuthService.shared` and `ReaderService.shared` directly, and the first of
/// those has a `private init`, so no test could substitute any of them. That
/// is why a 299-line view model driving two different write paths had zero
/// tests.
///
/// Which path a save takes, versioned reader or legacy preferences, is decided
/// behind this interface. The reducer only knows that saving can succeed or
/// fail.
@DependencyClient
nonisolated struct PreferencesClient: Sendable {
    var load: @Sendable () async throws -> PreferencesSnapshot
    var save: @Sendable (_ draft: PreferencesDraft, _ advancedIsOpen: Bool) async throws -> Void
    var addPin: @Sendable (_ name: String) async throws -> PinnedEntity
    var removePin: @Sendable (_ id: String) async throws -> Void
    var acceptSuggestion: @Sendable (_ id: String) async throws -> Void
    var dismissSuggestion: @Sendable (_ id: String) async throws -> Void
    var resetLearning: @Sendable () async throws -> Void
    var signOut: @Sendable () async -> Void
}

extension PreferencesClient: TestDependencyKey {
    /// Fails loudly on any call a test did not explicitly stub, which is what
    /// makes the tests assertions about behaviour rather than about whatever
    /// the network happened to do.
    static let testValue = PreferencesClient()
}

nonisolated extension DependencyValues {
    var preferencesClient: PreferencesClient {
        get { self[PreferencesClient.self] }
        set { self[PreferencesClient.self] = newValue }
    }
}

// MARK: - Live

extension PreferencesClient {
    /// Each sheet owns its base revision and credentials for one session.
    @MainActor
    static func live(auth: AuthService) -> PreferencesClient {
        let store = LiveStore(auth: auth)
        return PreferencesClient(
            load: { try await store.load() },
            save: { try await store.save(draft: $0, advancedIsOpen: $1) },
            addPin: { try await store.addPin(name: $0) },
            removePin: { try await store.removePin(id: $0) },
            acceptSuggestion: { try await store.acceptSuggestion(id: $0) },
            dismissSuggestion: { try await store.dismissSuggestion(id: $0) },
            resetLearning: { try await store.resetLearning() },
            signOut: { await store.signOut() }
        )
    }
}

@MainActor
private final class LiveStore {
    private let auth: AuthService
    private let sessionGeneration: UInt64
    private var reader: ReaderEnvelope?
    private var legacy: PreferencesPayload?
    private var pendingSave: PendingReaderSave?
    private var pendingResetID: String?

    init(auth: AuthService) {
        self.auth = auth
        self.sessionGeneration = auth.sessionGeneration
    }

    private var api: DailyAPIClient { DailyAPIClient(serverURL: AppConfig.backendURL) }

    private func token() throws -> String {
        try Task.checkCancellation()
        guard auth.sessionGeneration == sessionGeneration, let token = auth.getAccessToken() else {
            throw PreferencesError.sessionExpired
        }
        return token
    }

    func signOut() {
        guard sessionGeneration == auth.sessionGeneration else { return }
        auth.signOut()
    }

    // MARK: Load

    func load() async throws -> PreferencesSnapshot {
        let token = try token()

        reader = nil
        legacy = nil
        pendingSave = nil
        pendingResetID = nil

        // Reader model first. Only an absent or disabled capability permits
        // the legacy path, which is the rule the old view model applied too.
        do {
            let envelope = try await ReaderService.shared.fetch(token: token)
            try Task.checkCancellation()
            guard sessionGeneration == auth.sessionGeneration else { throw PreferencesError.sessionExpired }
            reader = envelope
            return PreferencesSnapshot(
                draft: Self.draft(from: envelope.profile),
                reader: ReaderSnapshot(
                    needsReview: envelope.needsReview,
                    rules: envelope.profile.policies
                        .filter { $0.kind != "lexical" }
                        .map { ReaderRule(id: $0.id, kind: $0.kind, value: $0.value) }
                )
            )
        } catch ReaderClientError.unavailable {
            try Task.checkCancellation()
        } catch {
            throw PreferencesError.from(error)
        }

        let preferences: PreferencesPayload
        do {
            preferences = try await api.preferences(token: token)
        } catch {
            throw PreferencesError.from(error)
        }
        try Task.checkCancellation()
        let pins = (try? await BackendService.shared.fetchEntityPins(accessToken: token)) ?? []
        let suggestions =
            (try? await BackendService.shared.fetchInterestSuggestions(accessToken: token)) ?? []

        try Task.checkCancellation()
        guard sessionGeneration == auth.sessionGeneration, preferences.userId == auth.currentUser?.id
        else { throw PreferencesError.sessionExpired }
        legacy = preferences
        return PreferencesSnapshot(
            draft: Self.draft(from: preferences),
            reader: nil,
            pins: pins.map { PinnedEntity(id: $0.id, name: $0.name) },
            suggestions: suggestions.map { TopicSuggestion(id: $0.id, topic: $0.topic) }
        )
    }

    // MARK: Save

    func save(draft: PreferencesDraft, advancedIsOpen: Bool) async throws {
        let token = try token()

        if let reader {
            try await saveReader(draft: draft, base: reader, token: token)
            return
        }
        try await saveLegacy(draft: draft, advancedIsOpen: advancedIsOpen, token: token)
    }

    private func saveReader(
        draft: PreferencesDraft,
        base: ReaderEnvelope,
        token: String
    ) async throws {
        let pending = PendingReaderSave(draft: draft, base: base, retrying: pendingSave)
        pendingSave = pending
        do {
            reader = try await ReaderService.shared.apply(pending.mutation, token: token)
        } catch {
            throw PreferencesError.from(error)
        }
        pendingSave = nil
        guard auth.sessionGeneration == sessionGeneration else { throw PreferencesError.sessionExpired }
        NotificationCenter.default.post(name: .readerPreferencesCommitted, object: nil)
    }

    private func saveLegacy(
        draft: PreferencesDraft,
        advancedIsOpen: Bool,
        token: String
    ) async throws {
        guard let legacy else { throw PreferencesError.conflict }
        do {
            let update = draft.update(over: legacy, advancedIsOpen: advancedIsOpen)
            self.legacy = try await api.savePreferences(update, token: token)
        } catch {
            throw PreferencesError.from(error)
        }
        guard auth.sessionGeneration == sessionGeneration else { throw PreferencesError.sessionExpired }
        NotificationCenter.default.post(name: .preferencesChanged, object: nil)
    }

    // MARK: Pins, suggestions, reset

    func addPin(name: String) async throws -> PinnedEntity {
        let token = try token()
        do {
            let pin = try await BackendService.shared.createEntityPin(
                name: name, accessToken: token
            )
            return PinnedEntity(id: pin.id, name: pin.name)
        } catch {
            throw PreferencesError.from(error)
        }
    }

    func removePin(id: String) async throws {
        let token = try token()
        do { try await BackendService.shared.deleteEntityPin(id: id, accessToken: token) }
        catch { throw PreferencesError.from(error) }
    }

    func acceptSuggestion(id: String) async throws {
        let token = try token()
        do { try await BackendService.shared.acceptInterestSuggestion(id: id, accessToken: token) }
        catch { throw PreferencesError.from(error) }
        guard auth.sessionGeneration == sessionGeneration else { throw PreferencesError.sessionExpired }
        NotificationCenter.default.post(name: .preferencesChanged, object: nil)
    }

    func dismissSuggestion(id: String) async throws {
        let token = try token()
        do { try await BackendService.shared.dismissInterestSuggestion(id: id, accessToken: token) }
        catch { throw PreferencesError.from(error) }
    }

    func resetLearning() async throws {
        let token = try token()
        guard let reader else { throw PreferencesError.conflict }
        let operationID = pendingResetID ?? UUID().uuidString.lowercased()
        pendingResetID = operationID
        do {
            self.reader = try await ReaderService.shared.resetLearning(
                base: reader, operationID: operationID, token: token
            )
        } catch {
            throw PreferencesError.from(error)
        }
        pendingResetID = nil
        pendingSave = nil
        guard auth.sessionGeneration == sessionGeneration else { throw PreferencesError.sessionExpired }
        ReaderFeedbackStore.shared.clear()
        ReadingEventTracker.shared.discardPending()
        NotificationCenter.default.post(name: .readerPreferencesCommitted, object: nil)
    }

    // MARK: Projections

    /// Project the reader profile down into the flat controls the screen shows.
    static func draft(from profile: ReaderProfile) -> PreferencesDraft {
        var draft = PreferencesDraft()
        draft.topics = profile.intents.filter { $0.kind == "topic" && $0.priority <= 1 }.map(\.label)
        draft.currentInterests = profile.intents
            .filter { $0.kind == "topic" && $0.priority > 1 }.map(\.label)
        draft.locations = profile.intents.filter { $0.kind == "place" }.map(\.label)
        draft.utilityPriorities = profile.intents.filter { $0.kind == "utility" }.map(\.label)
        draft.exclusions = profile.policies.filter { $0.kind == "lexical" }.map(\.value)
        draft.contentDepth = .init(rawValue: profile.depth) ?? .balanced
        draft.lifeContext = profile.context
        return draft
    }

    /// Same projection from the legacy typed payload.
    ///
    /// The `??` chains read the typed profile first and fall back to the loose
    /// `interests` blob, because accounts onboarded before `user_profile_v2`
    /// existed have their topics only in the second one.
    static func draft(from preferences: PreferencesPayload) -> PreferencesDraft {
        let profile = preferences.profile
        var draft = PreferencesDraft()
        draft.topics = profile.stableInterests ?? preferences.interests?.topics ?? []
        draft.currentInterests = profile.currentInterests ?? []
        draft.locations = profile.locations ?? preferences.interests?.locations ?? []
        draft.exclusions = profile.excludedTopics ?? preferences.interests?.excludedTopics ?? []
        draft.utilityPriorities = profile.utilityPriorities ?? []
        draft.contentDepth = .init(rawValue: profile.depth.rawValue) ?? .balanced
        draft.tonePreferences = profile.tonePreferences ?? ["neutral"]
        draft.lifeContext = profile.lifeContext ?? ""
        draft.promptText = preferences.aiProfile ?? ""
        draft.expertise = Self.expertise(inferredFrom: draft.promptText)
        return draft
    }

    /// The expertise control has no server field, so its position is recovered
    /// from the stored prompt. Same heuristic the old view ran inline, moved
    /// somewhere it can be read and tested.
    static func expertise(inferredFrom prompt: String) -> PreferencesDraft.Expertise {
        let text = prompt.lowercased()
        if text.contains("expert") || text.contains("technical") { return .expert }
        if text.contains("casual") || text.contains("beginner") { return .casual }
        return .intermediate
    }
}

/// An exact retry must reuse the generated intent and policy IDs as well as the operation ID.
struct PendingReaderSave {
    let draft: PreferencesDraft
    let mutation: ReaderMutation

    init(draft: PreferencesDraft, base: ReaderEnvelope, retrying previous: Self?) {
        if let previous, previous.draft == draft,
           previous.mutation.baseGeneration == base.generation,
           previous.mutation.baseRevision == base.revision {
            self = previous
            return
        }
        self.draft = draft
        let patch = ReaderPatch(
            intents: ReaderEditor.intents(
                base: base.profile.intents,
                topics: draft.topics,
                current: draft.currentInterests,
                places: draft.locations,
                utilities: draft.utilityPriorities
            ),
            policies: ReaderEditor.policies(
                base: base.profile.policies.filter { !draft.removedPolicyIDs.contains($0.id) },
                exclusions: draft.exclusions
            ),
            languages: nil,
            depth: draft.contentDepth.rawValue,
            context: draft.lifeContext
        )
        mutation = ReaderMutation(
            baseGeneration: base.generation,
            baseRevision: base.revision,
            patch: patch,
            confirmMigration: base.needsReview
        )
    }
}

extension PreferencesDraft {
    func update(over original: PreferencesPayload, advancedIsOpen: Bool) -> PreferencesUpdate {
        // Preserve typed fields the editor never displays as well as unknown keys.
        var profile = original.profile
        profile.stableInterests = topics
        profile.currentInterests = currentInterests
        profile.locations = locations
        if profile.excludedTopics != exclusions { profile.expandedExclusions = [] }
        profile.excludedTopics = exclusions
        profile.utilityPriorities = utilityPriorities
        profile.contentDepth = .init(rawValue: contentDepth.rawValue)
        profile.tonePreferences = tonePreferences
        profile.lifeContext = lifeContext

        var interests = original.interests ?? InterestsPayload.make(
            topics: nil, locations: nil, excludedTopics: nil
        )
        interests.topics = topics
        interests.locations = locations
        interests.excludedTopics = exclusions
        return PreferencesUpdate(
            aiProfile: outgoingPrompt(advancedIsOpen: advancedIsOpen),
            completed: true,
            interests: interests,
            userProfileV2: profile
        )
    }
}
