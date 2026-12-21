import ComposableArchitecture
import SwiftUI

/// The preference editor, driven by `PreferencesFeature`.
///
/// The view sends actions and renders state. It owns no draft fields of its
/// own, which the screen it replaces did: `contentStyle` and `expertiseLevel`
/// lived in `@State` where the view model could not see them, so a
/// view-model-level test could never have exercised the payload that Apply
/// actually sent.
struct PreferencesView: View {
    @Bindable var store: StoreOf<PreferencesFeature>

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: AppSpacing.xl) {
                    readerSection
                    interestsSection
                    currentFocusSection
                    if store.reader == nil {
                        pinnedEntitiesSection
                        suggestionsSection
                        if store.editingExtras {
                            ProgressView("Updating preferences…")
                        } else if let error = store.pinError {
                            Text(error)
                                .font(AppTypography.caption1)
                                .foregroundColor(BrandColors.error)
                        }
                    }
                    lifePrioritiesSection
                    contentStyleSection
                    locationsSection
                    lifeContextSection
                    if store.reader == nil { expertiseSection }
                    exclusionsSection
                    if store.reader == nil { advancedSection }
                    refineWithAIButton
                }
                .disabled(store.editingExtras)
                .padding(.horizontal, AppSpacing.lg)
                .padding(.top, AppSpacing.md)
                .padding(.bottom, AppSpacing.xxl)
            }
            .disabled(store.saved == nil || store.isSaving)
            .opacity(store.saved == nil ? 0 : 1)
            .background(Color(.systemBackground))
            .navigationTitle("Personalization")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { store.send(.cancelTapped) }
                }
                ToolbarItem(placement: .navigationBarTrailing) { applyButton }
            }
            .overlay {
                if store.isLoading {
                    ProgressView("Loading...")
                        .padding()
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.medium, style: .continuous))
                } else if store.saved == nil {
                    ContentUnavailableView {
                        Label("Preferences unavailable", systemImage: "exclamationmark.circle")
                    } actions: {
                        Button("Retry") { store.send(.onAppear) }
                    }
                }
            }
        }
        .task { store.send(.onAppear) }
        .onDisappear { store.send(.onDisappear) }
        .sheet(isPresented: $store.showAIChat) {
            OnboardingChatView { store.send(.aiChatFinished) }
        }
        .alert($store.scope(state: \.alert, action: \.alert))
        .alert($store.scope(state: \.confirmReset, action: \.confirmReset))
    }

    // MARK: - Toolbar

    private var applyButton: some View {
        Button {
            store.send(.applyTapped)
        } label: {
            if store.isSaving {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: BrandColors.primary))
            } else {
                Text("Save").font(AppTypography.body)
            }
        }
        .disabled(!store.canApply)
    }

    // MARK: - Sections

    @ViewBuilder
    private var readerSection: some View {
        if let reader = store.reader {
            if reader.needsReview {
                Text("These interests were imported from your previous profile. Review them before enabling the new reader model.")
                    .font(AppTypography.footnote)
                Toggle("I reviewed my interests and exclusions", isOn: $store.confirmsMigration)
            }
            Button("Reset learned preferences") { store.send(.resetLearningTapped) }
                .disabled(store.isSaving)
            Text("Keeps your explicit interests and exclusions; clears learned influence.")
                .font(AppTypography.caption1)

            if !store.visibleRules.isEmpty {
                section("Other Reader Rules") {
                    ForEach(store.visibleRules) { rule in
                        HStack {
                            Text("\(rule.kind): \(rule.value)").font(AppTypography.caption1)
                            Spacer()
                            Button("Remove") { store.send(.removeRule(rule.id)) }
                        }
                    }
                }
            }
        }
    }

    private var interestsSection: some View {
        section("Your Interests") {
            ChipFlowView(items: store.draft.topics) { store.send(.removeTopic($0)) }
            entryField(
                placeholder: "Add topic...",
                text: $store.newTopic,
                submit: { store.send(.addTopicTapped) }
            )
        }
    }

    private var currentFocusSection: some View {
        section("Current Focus") {
            if !store.draft.currentInterests.isEmpty {
                ChipFlowView(items: store.draft.currentInterests) {
                    store.send(.removeCurrentInterest($0))
                }
            }
            entryField(
                placeholder: "What matters right now?",
                text: $store.newCurrentInterest,
                submit: { store.send(.addCurrentInterestTapped) }
            )
        }
    }

    private var pinnedEntitiesSection: some View {
        section("Pinned People & Companies") {
            Text("A pinned entity gets a boost whenever it appears in a story's title or summary.")
                .font(AppTypography.caption1)
                .foregroundColor(BrandColors.textTertiary)
            if !store.pins.isEmpty {
                ChipFlowView(items: store.pins.map(\.name)) { name in
                    guard let pin = store.pins.first(where: { $0.name == name }) else { return }
                    store.send(.removePinTapped(id: pin.id))
                }
            }
            entryField(
                placeholder: "Add a person or company...",
                text: $store.newPin,
                submit: { store.send(.addPinTapped) },
                disabled: store.pins.count >= 20
            )
        }
    }

    @ViewBuilder
    private var suggestionsSection: some View {
        if !store.suggestions.isEmpty {
            section("Noticed a pattern") {
                Text("Based on what you've been reading. Add it, or dismiss if it's not a real interest.")
                    .font(AppTypography.caption1)
                    .foregroundColor(BrandColors.textTertiary)
                ForEach(store.suggestions) { suggestion in
                    HStack {
                        Text(suggestion.topic)
                            .font(AppTypography.body)
                            .foregroundColor(BrandColors.textPrimary)
                        Spacer()
                        Button("Dismiss") { store.send(.dismissSuggestionTapped(id: suggestion.id)) }
                            .font(AppTypography.caption1)
                            .foregroundColor(BrandColors.textTertiary)
                        Button("Add") { store.send(.acceptSuggestionTapped(id: suggestion.id)) }
                            .font(AppTypography.labelMedium)
                            .foregroundColor(BrandColors.primary)
                    }
                    .padding(.vertical, AppSpacing.xs)
                }
            }
        }
    }

    private var lifePrioritiesSection: some View {
        section("Life Priorities") {
            FlowLayout(spacing: AppSpacing.sm) {
                ForEach(PreferencesDraft.utilityPriorityOptions, id: \.self) { option in
                    let isSelected = store.draft.utilityPriorities.contains(option)
                    Button {
                        store.send(.toggleUtilityPriority(option))
                    } label: {
                        Text(option)
                            .font(AppTypography.caption1)
                            .foregroundColor(isSelected ? .white : BrandColors.textPrimary)
                            .padding(.horizontal, AppSpacing.md)
                            .padding(.vertical, AppSpacing.sm)
                            .background(isSelected ? BrandColors.primary : BrandColors.cardBackground.opacity(0.9))
                            .clipShape(Capsule())
                    }
                }
            }
        }
    }

    private var contentStyleSection: some View {
        section("Content Style") {
            picker(
                selection: $store.draft.contentDepth,
                cases: PreferencesDraft.ContentDepth.allCases,
                label: \.label
            )
        }
    }

    private var expertiseSection: some View {
        section("Expertise Level") {
            picker(
                selection: $store.draft.expertise,
                cases: PreferencesDraft.Expertise.allCases,
                label: \.label
            )
        }
    }

    private var locationsSection: some View {
        section("Location Relevance") {
            if !store.draft.locations.isEmpty {
                ChipFlowView(items: store.draft.locations) { store.send(.removeLocation($0)) }
            }
            entryField(
                placeholder: "Add city, country, or region...",
                text: $store.newLocation,
                submit: { store.send(.addLocationTapped) }
            )
        }
    }

    private var lifeContextSection: some View {
        section("Life Context") {
            TextEditor(text: $store.draft.lifeContext)
                .font(AppTypography.body)
                .foregroundColor(BrandColors.textPrimary)
                .frame(minHeight: 96, maxHeight: 160)
                .padding(AppSpacing.sm)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.medium, style: .continuous))
        }
    }

    private var exclusionsSection: some View {
        section(store.reader == nil ? "Excluded Topics" : "Hidden Phrases") {
            if store.reader != nil {
                Text("Hides titles and summaries containing these exact phrases. This is not a semantic topic ban.")
                    .font(AppTypography.caption1)
            }
            if !store.draft.exclusions.isEmpty {
                ChipFlowView(items: store.draft.exclusions) { store.send(.removeExclusion($0)) }
            }
            entryField(
                placeholder: "Add exclusion...",
                text: $store.newExclusion,
                submit: { store.send(.addExclusionTapped) }
            )
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { store.showAdvanced.toggle() }
            } label: {
                HStack(spacing: AppSpacing.xs) {
                    Image(systemName: store.showAdvanced ? "chevron.down" : "chevron.right")
                        .font(AppTypography.caption1)
                    Text("Advanced").font(AppTypography.labelMedium)
                }
                .foregroundColor(BrandColors.textSecondary)
            }

            if store.showAdvanced {
                Text("Raw AI prompt. Edits here override the structured controls above.")
                    .font(AppTypography.caption1)
                    .foregroundColor(BrandColors.textTertiary)

                TextEditor(text: $store.draft.promptText)
                    .font(AppTypography.body)
                    .foregroundColor(BrandColors.textPrimary)
                    .frame(minHeight: 160, maxHeight: 280)
                    .padding(AppSpacing.sm)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.medium, style: .continuous))
            }
        }
    }

    private var refineWithAIButton: some View {
        Button {
            HapticService.impact(.light)
            store.showAIChat = true
        } label: {
            HStack(spacing: AppSpacing.sm) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(AppTypography.actionIcon)
                Text("Refine with AI conversation").font(AppTypography.labelLarge)
            }
            .foregroundColor(BrandColors.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.md)
            .background(BrandColors.primary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.button, style: .continuous))
        }
    }

    // MARK: - Building blocks

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.md) {
            Text(title)
                .font(AppTypography.headline)
                .foregroundColor(BrandColors.textPrimary)
            content()
        }
    }

    private func entryField(
        placeholder: String,
        text: Binding<String>,
        submit: @escaping () -> Void,
        disabled: Bool = false
    ) -> some View {
        HStack(spacing: AppSpacing.sm) {
            TextField(placeholder, text: text)
                .font(AppTypography.body)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
            Button("Add", action: submit)
                .font(AppTypography.labelMedium)
                .foregroundColor(BrandColors.primary)
                .disabled(disabled || text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    /// A segmented picker rather than the slider the old screen used.
    ///
    /// The slider bound to a `Double` that was mapped through an index into a
    /// string array in two different places, one of which ran only at save
    /// time. A `CaseIterable` enum cannot be off by one.
    private func picker<Value: Hashable>(
        selection: Binding<Value>,
        cases: [Value],
        label: KeyPath<Value, String>
    ) -> some View {
        Picker("", selection: selection) {
            ForEach(cases, id: \.self) { value in
                Text(value[keyPath: label]).tag(value)
            }
        }
        .pickerStyle(.segmented)
    }
}

// MARK: - Chips

struct ChipFlowView: View {
    let items: [String]
    let onRemove: (String) -> Void

    var body: some View {
        FlowLayout(spacing: AppSpacing.sm) {
            ForEach(items, id: \.self) { item in
                HStack(spacing: AppSpacing.xs) {
                    Text(item)
                        .font(AppTypography.caption1)
                        .foregroundColor(BrandColors.textPrimary)
                    Button {
                        onRemove(item)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(AppTypography.caption2)
                            .foregroundColor(BrandColors.textTertiary)
                    }
                }
                .padding(.horizontal, AppSpacing.md)
                .padding(.vertical, AppSpacing.sm)
                .background(BrandColors.cardBackground.opacity(0.9))
                .clipShape(Capsule())
            }
        }
    }
}

/// Wraps its children onto as many lines as they need.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var origin = CGPoint.zero
        var lineHeight: CGFloat = 0
        var maxWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if origin.x + size.width > width, origin.x > 0 {
                origin.x = 0
                origin.y += lineHeight + spacing
                lineHeight = 0
            }
            origin.x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            maxWidth = max(maxWidth, origin.x - spacing)
        }
        return CGSize(width: maxWidth, height: origin.y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var origin = bounds.origin
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if origin.x + size.width > bounds.maxX, origin.x > bounds.minX {
                origin.x = bounds.minX
                origin.y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: origin, proposal: ProposedViewSize(size))
            origin.x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// MARK: - Previews

#Preview("Loaded") {
    PreferencesView(
        store: Store(
            initialState: PreferencesFeature.State(
                draft: .preview,
                saved: .preview,
                phase: .ready
            )
        ) { PreferencesFeature() }
    )
}

#Preview("Saving") {
    PreferencesView(
        store: Store(
            initialState: PreferencesFeature.State(
                draft: .preview,
                saved: PreferencesDraft(),
                phase: .saving
            )
        ) { PreferencesFeature() }
    )
}

#Preview("Loading") {
    PreferencesView(
        store: Store(initialState: PreferencesFeature.State()) { PreferencesFeature() }
    )
}

extension PreferencesDraft {
    static let preview: Self = {
        var draft = PreferencesDraft()
        draft.topics = ["Semiconductors", "Monetary policy"]
        draft.currentInterests = ["Export controls"]
        draft.locations = ["Taiwan"]
        draft.exclusions = ["Celebrity gossip"]
        draft.utilityPriorities = ["Career", "Investing"]
        draft.contentDepth = .deep
        draft.lifeContext = "Works in supply chain."
        return draft
    }()
}
