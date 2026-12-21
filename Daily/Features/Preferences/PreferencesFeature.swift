import ComposableArchitecture
import Foundation

/// The preference editor.
///
/// Scope is one screen. Nothing else in Daily uses The Composable
/// Architecture, there is no app-level store, and `ProfileView` builds this
/// one at the point of presentation.
///
/// Four things here were defects in the `ObservableObject` this replaces:
///
/// 1. `isLoading` and `isSaving` were independent booleans and could both be
///    true. `Phase` makes that unrepresentable.
/// 2. A failed save left the reader with an error and no guarantee about their
///    edits. Here a failure never touches `draft`.
/// 3. Dismissing mid-save left the request running against a destroyed
///    `@StateObject`. Here the effect is cancellable and is cancelled on exit.
/// 4. None of it had a test, because the view model reached for three
///    singletons and the view constructed it with no parameters.
///
/// `nonisolated` on the reducer and its nested types is not decoration: the
/// app target sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, which would
/// otherwise make `CancelID`'s `Hashable` conformance main-actor isolated and
/// unable to satisfy the `Sendable` requirement on `Effect.cancellable(id:)`.
@Reducer
nonisolated struct PreferencesFeature {
    @ObservableState
    struct State: Equatable {
        var draft = PreferencesDraft()
        /// The last state the server confirmed. `nil` until the first load.
        var saved: PreferencesDraft?
        var phase: Phase = .loading
        var reader: ReaderSnapshot?
        var pins: [PinnedEntity] = []
        var suggestions: [TopicSuggestion] = []

        /// Required before a migrated profile can be written back.
        var confirmsMigration = false
        /// Pin and suggestion failures are deliberately not fatal to the
        /// screen, so they get their own line rather than the main alert.
        var pinError: String?
        var editingExtras = false

        // Text field buffers. Local to the screen, never sent anywhere.
        var newTopic = ""
        var newCurrentInterest = ""
        var newLocation = ""
        var newExclusion = ""
        var newPin = ""
        var showAdvanced = false
        var showAIChat = false

        @Presents var alert: AlertState<Action.Alert>?
        @Presents var confirmReset: AlertState<Action.ConfirmReset>?

        var isLoading: Bool { phase == .loading }
        var isSaving: Bool { phase == .saving }

        /// Unanswerable on the old screen, which had no saved copy.
        var hasChanges: Bool { saved.map { $0 != draft } ?? false }

        /// A migrated reader must tick the review box before writing back.
        var canApply: Bool {
            guard phase == .ready, saved != nil, !editingExtras else { return false }
            if reader?.needsReview == true, !confirmsMigration { return false }
            return true
        }

        var visibleRules: [ReaderRule] {
            (reader?.rules ?? []).filter { !draft.removedPolicyIDs.contains($0.id) }
        }

        enum Phase: Equatable, Sendable { case loading, ready, saving }
    }

    enum Action: BindableAction, Equatable {
        case binding(BindingAction<State>)

        case onAppear
        case loadResponse(Result<PreferencesSnapshot, PreferencesError>)

        case applyTapped
        case saveResponse(Result<Bool, PreferencesError>)

        case cancelTapped
        case onDisappear

        case addTopicTapped
        case addCurrentInterestTapped
        case addLocationTapped
        case addExclusionTapped
        case removeTopic(String)
        case removeCurrentInterest(String)
        case removeLocation(String)
        case removeExclusion(String)
        case toggleUtilityPriority(String)
        case removeRule(String)

        case addPinTapped
        case pinAdded(Result<PinnedEntity, PreferencesError>)
        case removePinTapped(id: String)
        case acceptSuggestionTapped(id: String)
        case dismissSuggestionTapped(id: String)
        case pinRemoved(id: String)
        case suggestionUpdated(id: String, accepted: Bool)
        case sideEffectFailed(PreferencesError)

        case resetLearningTapped
        case confirmReset(PresentationAction<ConfirmReset>)
        case resetResponse(Result<Bool, PreferencesError>)

        case alert(PresentationAction<Alert>)
        case aiChatFinished

        enum Alert: Equatable { case signIn }
        enum ConfirmReset: Equatable { case confirm }
    }

    /// One id for the write effect. Apply, reset and teardown all use it, so a
    /// second Apply cannot race the first and leaving cancels what is in
    /// flight.
    private enum CancelID: Hashable { case load, write }

    @Dependency(\.preferencesClient) var client
    @Dependency(\.dismiss) var dismiss

    var body: some ReducerOf<Self> {
        BindingReducer()

        Reduce { state, action in
            switch action {
            case .binding:
                return .none

            // MARK: Load

            case .onAppear:
                guard state.saved == nil else { return .none }
                state.phase = .loading
                return .run { send in
                    do { await send(.loadResponse(.success(try await client.load()))) }
                    catch { await send(.loadResponse(.failure(PreferencesError.from(error)))) }
                }
                .cancellable(id: CancelID.load, cancelInFlight: true)

            case let .loadResponse(.success(snapshot)):
                state.confirmsMigration = false
                state.draft = snapshot.draft
                state.saved = snapshot.draft
                state.reader = snapshot.reader
                state.pins = snapshot.pins
                state.suggestions = snapshot.suggestions
                state.phase = .ready
                return .none

            case let .loadResponse(.failure(error)):
                state.phase = .ready
                state.alert = .failure(error, loading: true)
                return .none

            // MARK: Apply

            case .applyTapped:
                // A second tap while the first is in flight is not a queued
                // save and not a cancellation. It is nothing.
                guard state.canApply else { return .none }
                state.phase = .saving
                let draft = state.draft
                let advancedIsOpen = state.showAdvanced
                return .run { send in
                    do {
                        try await client.save(draft, advancedIsOpen)
                        await send(.saveResponse(.success(true)))
                    } catch {
                        await send(.saveResponse(.failure(PreferencesError.from(error))))
                    }
                }
                .cancellable(id: CancelID.write)

            case .saveResponse(.success):
                // `saved` advances only here, so `hasChanges` goes false when
                // the server has actually taken the edit and not before.
                state.saved = state.draft
                state.phase = .ready
                return .run { _ in await dismiss() }

            case let .saveResponse(.failure(error)):
                // `draft` is untouched on purpose: a reader who just typed six
                // topics and lost their connection still has all six.
                state.phase = .ready
                state.alert = .failure(error)
                return .none

            // MARK: Leaving

            case .cancelTapped:
                return .concatenate(
                    .cancel(id: CancelID.load),
                    .cancel(id: CancelID.write),
                    .run { _ in await dismiss() }
                )

            case .onDisappear:
                return .merge(.cancel(id: CancelID.load), .cancel(id: CancelID.write))

            // MARK: Draft editing

            case .addTopicTapped:
                if state.draft.add(state.newTopic, to: \.topics) { state.newTopic = "" }
                return .none

            case .addCurrentInterestTapped:
                if state.draft.add(state.newCurrentInterest, to: \.currentInterests) {
                    state.newCurrentInterest = ""
                }
                return .none

            case .addLocationTapped:
                if state.draft.add(state.newLocation, to: \.locations) { state.newLocation = "" }
                return .none

            case .addExclusionTapped:
                if state.draft.add(state.newExclusion, to: \.exclusions) { state.newExclusion = "" }
                return .none

            case let .removeTopic(value):
                state.draft.remove(value, from: \.topics)
                return .none

            case let .removeCurrentInterest(value):
                state.draft.remove(value, from: \.currentInterests)
                return .none

            case let .removeLocation(value):
                state.draft.remove(value, from: \.locations)
                return .none

            case let .removeExclusion(value):
                state.draft.remove(value, from: \.exclusions)
                return .none

            case let .toggleUtilityPriority(option):
                state.draft.toggleUtilityPriority(option)
                return .none

            case let .removeRule(id):
                state.draft.removedPolicyIDs.insert(id)
                return .none

            // MARK: Pins and suggestions
            //
            // These write immediately rather than on Apply, because that is
            // how the server models them. They are best-effort: a failure
            // shows on its own line and never blocks the main save.

            case .addPinTapped:
                let name = state.newPin.trimmingCharacters(in: .whitespacesAndNewlines)
                guard state.canApply, !name.isEmpty, state.pins.count < 20 else { return .none }
                state.editingExtras = true
                state.pinError = nil
                return .run { send in
                    do { await send(.pinAdded(.success(try await client.addPin(name)))) }
                    catch { await send(.pinAdded(.failure(PreferencesError.from(error)))) }
                }
                .cancellable(id: CancelID.write)

            case let .pinAdded(.success(pin)):
                state.editingExtras = false
                state.newPin = ""
                if !state.pins.contains(where: { $0.id == pin.id }) { state.pins.append(pin) }
                return .none

            case let .removePinTapped(id):
                guard state.canApply, state.pins.contains(where: { $0.id == id }) else { return .none }
                state.editingExtras = true
                state.pinError = nil
                return .run { send in
                    do {
                        try await client.removePin(id)
                        await send(.pinRemoved(id: id))
                    } catch { await send(.sideEffectFailed(PreferencesError.from(error))) }
                }
                .cancellable(id: CancelID.write)

            case let .pinRemoved(id):
                state.editingExtras = false
                state.pins.removeAll { $0.id == id }
                return .none

            case let .acceptSuggestionTapped(id), let .dismissSuggestionTapped(id):
                guard state.canApply, state.suggestions.contains(where: { $0.id == id }) else { return .none }
                state.editingExtras = true
                state.pinError = nil
                let accepted = action == .acceptSuggestionTapped(id: id)
                return .run { send in
                    do {
                        if accepted { try await client.acceptSuggestion(id) }
                        else { try await client.dismissSuggestion(id) }
                        await send(.suggestionUpdated(id: id, accepted: accepted))
                    } catch { await send(.sideEffectFailed(PreferencesError.from(error))) }
                }
                .cancellable(id: CancelID.write)

            case let .suggestionUpdated(id, accepted):
                state.editingExtras = false
                if accepted, let suggestion = state.suggestions.first(where: { $0.id == id }) {
                    state.draft.add(suggestion.topic, to: \.topics)
                    state.saved?.add(suggestion.topic, to: \.topics)
                }
                state.suggestions.removeAll { $0.id == id }
                return .none

            case let .pinAdded(.failure(error)), let .sideEffectFailed(error):
                state.editingExtras = false
                if error == .sessionExpired { state.alert = .failure(error) }
                else { state.pinError = error.displayText }
                return .none

            // MARK: Reset learning

            case .resetLearningTapped:
                state.confirmReset = .resetLearning
                return .none

            case .confirmReset(.presented(.confirm)):
                state.phase = .saving
                return .run { send in
                    do {
                        try await client.resetLearning()
                        await send(.resetResponse(.success(true)))
                    } catch {
                        await send(.resetResponse(.failure(PreferencesError.from(error))))
                    }
                }
                .cancellable(id: CancelID.write)

            case .confirmReset:
                return .none

            case .resetResponse(.success):
                state.phase = .ready
                return .none

            case let .resetResponse(.failure(error)):
                state.phase = .ready
                state.alert = .failure(error)
                return .none

            // MARK: Alert

            case .alert(.presented(.signIn)):
                return .run { _ in
                    await client.signOut()
                    await dismiss()
                }

            case .alert:
                return .none

            case .aiChatFinished:
                // The chat rewrites the profile server-side, so the draft on
                // screen is stale. Clearing `saved` is what re-arms `onAppear`.
                state.saved = nil
                return .send(.onAppear)
            }
        }
        .ifLet(\.$alert, action: \.alert)
        .ifLet(\.$confirmReset, action: \.confirmReset)
    }
}

// MARK: - Alerts

nonisolated extension AlertState where Action == PreferencesFeature.Action.Alert {
    static func failure(_ error: PreferencesError, loading: Bool = false) -> Self {
        AlertState {
            TextState(error == .sessionExpired ? "Session expired" : (loading ? "Could not load preferences" : "Could not save"))
        } actions: {
            if error == .sessionExpired {
                ButtonState(action: .signIn) { TextState("Sign in") }
            } else {
                ButtonState(role: .cancel) { TextState("OK") }
            }
        } message: {
            TextState(error.displayText)
        }
    }
}

nonisolated extension AlertState where Action == PreferencesFeature.Action.ConfirmReset {
    static let resetLearning = AlertState {
        TextState("Reset learned preferences?")
    } actions: {
        ButtonState(role: .destructive, action: .confirm) {
            TextState("Reset learned preferences")
        }
        ButtonState(role: .cancel) { TextState("Cancel") }
    } message: {
        TextState(
            """
            Your explicit interests and rules stay. Learned feedback and \
            reading history used for personalization will be cleared.
            """
        )
    }
}
