import ComposableArchitecture
import DailyAPI
import XCTest

@testable import Daily

/// State-transition tests for the preference editor.
///
/// The screen this replaces had none. It could not have had any: the view
/// model reached for `BackendService.shared`, `AuthService.shared` and
/// `ReaderService.shared` directly, `BackendService` has a `private init`, and
/// the view constructed the model with no parameters. Nothing could be
/// substituted, so nothing could be asserted.
///
/// Every test below overrides `preferencesClient` and nothing else. Any call
/// a test does not stub trips the `@DependencyClient` failure, so these are
/// assertions about the reducer rather than about the network.
@MainActor
final class PreferencesFeatureTests: XCTestCase {
    // MARK: - Fixtures

    nonisolated private static func draft(topics: [String] = ["semiconductors"]) -> PreferencesDraft {
        var draft = PreferencesDraft()
        draft.topics = topics
        draft.locations = ["Taiwan"]
        draft.contentDepth = .deep
        return draft
    }

    nonisolated private static func snapshot(
        draft: PreferencesDraft = draft(),
        reader: ReaderSnapshot? = nil
    ) -> PreferencesSnapshot {
        PreferencesSnapshot(draft: draft, reader: reader)
    }

    // MARK: - Load

    func testLoadPopulatesDraftAndSavedTogether() async {
        let snapshot = Self.snapshot()
        let store = TestStore(initialState: PreferencesFeature.State()) {
            PreferencesFeature()
        } withDependencies: {
            $0.preferencesClient.load = { snapshot }
        }

        await store.send(.onAppear)  // State() already starts in .loading
        await store.receive(.loadResponse(.success(snapshot))) {
            $0.draft = snapshot.draft
            $0.saved = snapshot.draft
            $0.reader = nil
            $0.phase = .ready
        }

        // The invariant the old screen could not express: nothing is dirty
        // immediately after a load.
        XCTAssertFalse(store.state.hasChanges)
        XCTAssertTrue(store.state.canApply)
    }

    func testLoadFailureLeavesTheScreenUsableAndExplains() async {
        let store = TestStore(initialState: PreferencesFeature.State()) {
            PreferencesFeature()
        } withDependencies: {
            $0.preferencesClient.load = { throw PreferencesError.message("offline") }
        }

        await store.send(.onAppear)  // State() already starts in .loading
        await store.receive(.loadResponse(.failure(.message("offline")))) {
            $0.phase = .ready
            $0.alert = .failure(.message("offline"), loading: true)
        }
        XCTAssertFalse(store.state.canApply)
        await store.send(.applyTapped)
    }

    func testRetryAfterFailedLoadEnablesSaveOnlyAfterReceivingTheProfile() async {
        let snapshot = Self.snapshot()
        let store = TestStore(initialState: PreferencesFeature.State(phase: .ready)) {
            PreferencesFeature()
        } withDependencies: {
            $0.preferencesClient.load = { snapshot }
        }

        await store.send(.onAppear) { $0.phase = .loading }
        await store.receive(.loadResponse(.success(snapshot))) {
            $0.draft = snapshot.draft
            $0.saved = snapshot.draft
            $0.phase = .ready
        }
        XCTAssertTrue(store.state.canApply)
    }

    func testReaderRetryKeepsGeneratedIDsOnlyForSameEdit() throws {
        let json = #"""
        {"profile":{"schemaVersion":3,"intents":[],"policies":[],"languages":[],"depth":"deep","context":""},
         "revision":3,"learningRevision":1,"generation":2,"migrationStatus":"ready"}
        """#
        let base = try JSONDecoder().decode(ReaderEnvelope.self, from: Data(json.utf8))
        var draft = Self.draft()
        draft.exclusions = ["politics"]
        let first = PendingReaderSave(draft: draft, base: base, retrying: nil)
        let retry = PendingReaderSave(draft: draft, base: base, retrying: first)
        XCTAssertEqual(first.mutation.operationId, retry.mutation.operationId)
        XCTAssertEqual(first.mutation.patch, retry.mutation.patch)
        draft.topics.append("transport")
        let edited = PendingReaderSave(draft: draft, base: base, retrying: retry)
        XCTAssertNotEqual(edited.mutation.operationId, first.mutation.operationId)
    }

    func testSavingLegacyPreferencesPreservesUneditedFieldsAndRemovesStaleExpansions() throws {
        let json = #"""
        {"user_id":"reader","interests":{"people":["Alice"],"notes":"stored"},
         "user_profile_v2":{"people":["Alice"],"industries":["chips"],"future":42,
         "excluded_topics":["sports"],"expanded_exclusions":["tennis"]}}
        """#
        let original = try JSONDecoder().decode(PreferencesPayload.self, from: Data(json.utf8))
        var draft = Self.draft()
        draft.exclusions = ["sports"]
        let update = draft.update(over: original, advancedIsOpen: false)
        XCTAssertEqual(update.userProfileV2?.stableInterests, draft.topics)
        XCTAssertEqual(update.userProfileV2?.people, ["Alice"])
        XCTAssertEqual(update.userProfileV2?.industries, ["chips"])
        XCTAssertEqual(update.userProfileV2?.unknownFields["future"] as? Int, 42)
        XCTAssertEqual(update.userProfileV2?.expandedExclusions, ["tennis"])
        XCTAssertEqual(update.interests?.people, ["Alice"])
        XCTAssertEqual(update.interests?.notes, "stored")

        draft.exclusions = []
        XCTAssertEqual(draft.update(over: original, advancedIsOpen: false).userProfileV2?.expandedExclusions, [])
    }

    func testSecondOnAppearDoesNotReload() async {
        // `.task` fires again when the sheet returns from the AI chat sheet.
        // Reloading there would silently discard whatever the reader typed.
        let store = TestStore(
            initialState: PreferencesFeature.State(draft: Self.draft(), saved: Self.draft(), phase: .ready)
        ) {
            PreferencesFeature()
        }

        await store.send(.onAppear)
    }

    // MARK: - Editing

    func testEditingMakesTheDraftDirtyWithoutTouchingSaved() async {
        let store = await readyStore()

        await store.send(.binding(.set(\.newTopic, "monetary policy"))) {
            $0.newTopic = "monetary policy"
        }
        await store.send(.addTopicTapped) {
            $0.draft.topics = ["semiconductors", "monetary policy"]
            $0.newTopic = ""
        }

        XCTAssertTrue(store.state.hasChanges)
        XCTAssertEqual(store.state.saved?.topics, ["semiconductors"])
    }

    func testAddingTrimsAndRefusesDuplicates() async {
        let store = await readyStore()

        // Whitespace only: nothing is added and the field keeps its content,
        // so the reader can see what they typed.
        await store.send(.binding(.set(\.newTopic, "   "))) { $0.newTopic = "   " }
        await store.send(.addTopicTapped)

        await store.send(.binding(.set(\.newTopic, "  semiconductors  "))) {
            $0.newTopic = "  semiconductors  "
        }
        await store.send(.addTopicTapped)
        XCTAssertEqual(store.state.draft.topics, ["semiconductors"])

        await store.send(.binding(.set(\.newTopic, " Taiwan fabs "))) {
            $0.newTopic = " Taiwan fabs "
        }
        await store.send(.addTopicTapped) {
            $0.draft.topics = ["semiconductors", "Taiwan fabs"]
            $0.newTopic = ""
        }
    }

    func testRemovingATopicIsDirty() async {
        let store = await readyStore()

        await store.send(.removeTopic("semiconductors")) { $0.draft.topics = [] }
        XCTAssertTrue(store.state.hasChanges)
    }

    // MARK: - Apply

    func testApplySavesThenDismisses() async {
        let dismissed = LockIsolated(false)
        let store = await readyStore {
            $0.preferencesClient.save = { _, _ in }
            $0.dismiss = DismissEffect { dismissed.setValue(true) }
        }

        await store.send(.removeTopic("semiconductors")) { $0.draft.topics = [] }
        await store.send(.applyTapped) { $0.phase = .saving }
        await store.receive(.saveResponse(.success(true))) {
            $0.saved = $0.draft
            $0.phase = .ready
        }

        XCTAssertFalse(store.state.hasChanges, "saved advances only once the server took it")
        XCTAssertTrue(dismissed.value)
    }

    /// The defect this replaces. The old screen surfaced the failure and left
    /// the draft's fate to `@StateObject` teardown, so backing out of the
    /// sheet after a failed save lost every edit.
    func testFailedSaveKeepsTheReadersEdits() async {
        let store = await readyStore {
            $0.preferencesClient.save = { _, _ in throw PreferencesError.message("offline") }
        }

        await store.send(.binding(.set(\.newTopic, "monetary policy"))) {
            $0.newTopic = "monetary policy"
        }
        await store.send(.addTopicTapped) {
            $0.draft.topics = ["semiconductors", "monetary policy"]
            $0.newTopic = ""
        }
        await store.send(.applyTapped) { $0.phase = .saving }
        await store.receive(.saveResponse(.failure(.message("offline")))) {
            $0.phase = .ready
            $0.alert = .failure(.message("offline"))
        }

        XCTAssertEqual(store.state.draft.topics, ["semiconductors", "monetary policy"])
        XCTAssertTrue(store.state.hasChanges, "the edit is still unsaved, and still there")
    }

    /// The old `save()` opened with `guard !isSaving else { return false }`,
    /// which was correct and untested. This is the test.
    func testRepeatedApplyTapsSaveExactlyOnce() async {
        let calls = LockIsolated(0)
        let store = await readyStore {
            $0.preferencesClient.save = { _, _ in
                calls.withValue { $0 += 1 }
                try await Task.never()
            }
            $0.dismiss = DismissEffect {}
        }

        await store.send(.applyTapped) { $0.phase = .saving }
        // Three more impatient taps while the first request is in flight.
        await store.send(.applyTapped)
        await store.send(.applyTapped)
        await store.send(.applyTapped)

        XCTAssertEqual(calls.value, 1)
        await store.send(.onDisappear)
    }

    /// The old screen's request outlived the `@StateObject` that started it
    /// and wrote its result into a view model nothing was observing.
    func testDismissingMidSaveCancelsTheRequest() async {
        let finished = LockIsolated(false)
        let store = await readyStore {
            $0.preferencesClient.save = { _, _ in
                try await Task.never()
                finished.setValue(true)
            }
            $0.dismiss = DismissEffect {}
        }

        await store.send(.applyTapped) { $0.phase = .saving }
        // TestStore fails the test if an effect is still running at the end,
        // so this passing is the assertion that the effect was cancelled.
        await store.send(.cancelTapped)
        XCTAssertFalse(finished.value)
    }

    func testExpiredSessionOffersSignInRatherThanARawBody() async {
        let dismissed = LockIsolated(false)
        let signedOut = LockIsolated(false)
        let store = await readyStore {
            $0.preferencesClient.signOut = { signedOut.setValue(true) }
            $0.preferencesClient.save = { _, _ in throw PreferencesError.sessionExpired }
            $0.dismiss = DismissEffect { dismissed.setValue(true) }
        }

        await store.send(.applyTapped) { $0.phase = .saving }
        await store.receive(.saveResponse(.failure(.sessionExpired))) {
            $0.phase = .ready
            $0.alert = .failure(.sessionExpired)
        }

        await store.send(.alert(.presented(.signIn))) { $0.alert = nil }
        await store.finish()
        XCTAssertTrue(signedOut.value)
        XCTAssertTrue(dismissed.value)
    }

    func testValidationFailureNamesTheField() async {
        let error = PreferencesError.invalidField(
            name: "body.ai_profile", message: "String should have at least 1 character"
        )
        let store = await readyStore {
            $0.preferencesClient.save = { _, _ in throw error }
        }

        await store.send(.applyTapped) { $0.phase = .saving }
        await store.receive(.saveResponse(.failure(error))) {
            $0.phase = .ready
            $0.alert = .failure(error)
        }
        XCTAssertEqual(
            error.displayText,
            "body.ai_profile: String should have at least 1 character"
        )
    }

    // MARK: - Migration gate

    func testAMigratedProfileCannotBeWrittenBackUnreviewed() async {
        let snapshot = Self.snapshot(
            reader: ReaderSnapshot(
                needsReview: true,
                rules: [ReaderRule(id: "rule-1", kind: "source", value: "example.com")]
            )
        )
        let store = TestStore(initialState: PreferencesFeature.State()) {
            PreferencesFeature()
        } withDependencies: {
            $0.preferencesClient.load = { snapshot }
        }

        await store.send(.onAppear)  // State() already starts in .loading
        await store.receive(.loadResponse(.success(snapshot))) {
            $0.draft = snapshot.draft
            $0.saved = snapshot.draft
            $0.reader = snapshot.reader
            $0.phase = .ready
        }

        XCTAssertFalse(store.state.canApply, "Save stays disabled until the box is ticked")
        await store.send(.applyTapped)  // no effect, no state change

        await store.send(.binding(.set(\.confirmsMigration, true))) { $0.confirmsMigration = true }
        XCTAssertTrue(store.state.canApply)
    }

    func testRemovingAReaderRuleHidesItPending() async {
        let rule = ReaderRule(id: "rule-1", kind: "source", value: "example.com")
        let store = TestStore(
            initialState: PreferencesFeature.State(
                draft: Self.draft(),
                saved: Self.draft(),
                phase: .ready,
                reader: ReaderSnapshot(needsReview: false, rules: [rule])
            )
        ) {
            PreferencesFeature()
        }

        XCTAssertEqual(store.state.visibleRules, [rule])
        await store.send(.removeRule("rule-1")) { $0.draft.removedPolicyIDs = ["rule-1"] }
        XCTAssertTrue(store.state.visibleRules.isEmpty)
        XCTAssertTrue(store.state.hasChanges)
    }

    // MARK: - Best-effort side effects

    /// A pin that fails must not look like a failed save, because it is not
    /// one: the reader's draft is untouched and Apply still works.
    func testAFailedPinDoesNotBlockTheScreen() async {
        let store = await readyStore {
            $0.preferencesClient.addPin = { _ in throw PreferencesError.message("pin service down") }
        }

        await store.send(.binding(.set(\.newPin, "TSMC"))) { $0.newPin = "TSMC" }
        await store.send(.addPinTapped) { $0.editingExtras = true }
        await store.receive(.pinAdded(.failure(.message("pin service down")))) {
            $0.editingExtras = false
            $0.pinError = "pin service down"
        }

        XCTAssertNil(store.state.alert, "a pin failure is not a save failure")
        XCTAssertEqual(store.state.phase, .ready)
    }

    func testPinsAreCappedAtTwenty() async {
        let pins = (0..<20).map { PinnedEntity(id: "\($0)", name: "pin-\($0)") }
        let store = TestStore(
            initialState: PreferencesFeature.State(
                draft: Self.draft(), saved: Self.draft(), phase: .ready, pins: pins
            )
        ) {
            PreferencesFeature()
        }

        await store.send(.binding(.set(\.newPin, "one too many"))) { $0.newPin = "one too many" }
        await store.send(.addPinTapped)  // refused, no request
    }

    func testAcceptedSuggestionSurvivesTheNextSave() async {
        let suggestion = TopicSuggestion(id: "s-1", topic: "export controls")
        let store = TestStore(
            initialState: PreferencesFeature.State(
                draft: Self.draft(), saved: Self.draft(), phase: .ready, suggestions: [suggestion]
            )
        ) {
            PreferencesFeature()
        } withDependencies: {
            $0.preferencesClient.acceptSuggestion = { _ in }
        }

        await store.send(.acceptSuggestionTapped(id: "s-1")) { $0.editingExtras = true }
        XCTAssertFalse(store.state.canApply)
        await store.receive(.suggestionUpdated(id: "s-1", accepted: true)) {
            $0.editingExtras = false
            $0.suggestions = []
            $0.draft.topics.append("export controls")
            $0.saved?.topics.append("export controls")
        }
        XCTAssertFalse(store.state.hasChanges)
    }

    func testConflictingSuggestionRemainsVisibleAndExplainsFailure() async {
        let suggestion = TopicSuggestion(id: "s-1", topic: "energy")
        let store = TestStore(initialState: PreferencesFeature.State(
            draft: Self.draft(), saved: Self.draft(), phase: .ready, suggestions: [suggestion]
        )) {
            PreferencesFeature()
        } withDependencies: {
            $0.preferencesClient.acceptSuggestion = { _ in throw PreferencesError.conflict }
        }

        await store.send(.acceptSuggestionTapped(id: suggestion.id)) { $0.editingExtras = true }
        await store.receive(.sideEffectFailed(.conflict)) {
            $0.editingExtras = false
            $0.pinError = PreferencesError.conflict.displayText
        }
        XCTAssertEqual(store.state.suggestions, [suggestion])
    }

    // MARK: - Helpers

    private func readyStore(
        _ dependencies: (inout DependencyValues) -> Void = { _ in }
    ) async -> TestStoreOf<PreferencesFeature> {
        TestStore(
            initialState: PreferencesFeature.State(
                draft: Self.draft(), saved: Self.draft(), phase: .ready
            ),
            reducer: { PreferencesFeature() },
            withDependencies: dependencies
        )
    }
}

/// The prompt composition is pure now, so it gets tested directly. It used to
/// be a method on the view that mutated the view model as a side effect and
/// read two of its inputs from `@State`.
final class PreferencesDraftTests: XCTestCase {
    func testComposedPromptIncludesEveryFilledSection() {
        var draft = PreferencesDraft()
        draft.topics = ["semiconductors"]
        draft.currentInterests = ["export controls"]
        draft.utilityPriorities = ["Career"]
        draft.locations = ["Taiwan"]
        draft.exclusions = ["celebrity gossip"]
        draft.lifeContext = "  works in supply chain  "
        draft.contentDepth = .deep
        draft.expertise = .expert

        XCTAssertEqual(
            draft.composedPrompt,
            "Interested in: semiconductors. Current focus: export controls. "
                + "This matters to my life: Career. Location relevance: Taiwan. "
                + "Content preference: Deep. Expertise level: Expert. "
                + "Exclude: celebrity gossip. Context: works in supply chain."
        )
    }

    func testEmptyDraftStillStatesDepthAndExpertise() {
        XCTAssertEqual(
            PreferencesDraft().composedPrompt,
            "Content preference: Balanced. Expertise level: Intermediate."
        )
    }

    /// Opening Advanced means the reader is writing the prompt themselves, so
    /// the structured controls must stop overwriting it.
    func testAdvancedPromptWinsOnlyWhenOpenAndNonEmpty() {
        var draft = PreferencesDraft()
        draft.topics = ["semiconductors"]
        draft.promptText = "my own words"

        XCTAssertEqual(draft.outgoingPrompt(advancedIsOpen: true), "my own words")
        XCTAssertEqual(draft.outgoingPrompt(advancedIsOpen: false), draft.composedPrompt)

        draft.promptText = ""
        XCTAssertEqual(draft.outgoingPrompt(advancedIsOpen: true), draft.composedPrompt)
    }

    func testTogglingAUtilityPriorityIsSymmetric() {
        var draft = PreferencesDraft()
        draft.toggleUtilityPriority("Career")
        XCTAssertEqual(draft.utilityPriorities, ["Career"])
        draft.toggleUtilityPriority("Career")
        XCTAssertEqual(draft.utilityPriorities, [])
    }
}
