import SwiftUI

struct TuneView: View {
    @ObservedObject var viewModel: TuneViewModel
    @Binding var selectedTab: MainTabView.AppTab
    @Environment(\.dismiss) private var dismiss
    @State private var readerDestination: ArticleReaderDestination?
    var presentedAsSheet: Bool = false

    private static let suggestedPrompts: [String] = [
        "Less national news",
        "More startups",
        "More long-reads"
    ]

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    TuneComposer(
                        text: $viewModel.inputText,
                        isStreaming: viewModel.isStreaming,
                        isDiscussion: viewModel.currentThread != nil,
                        onSend: { Task { await viewModel.sendComposerMessage() } }
                    )

                    if viewModel.showSuggestedChips && viewModel.currentThread == nil {
                        suggestedChipsRow
                    }

                    if viewModel.isStreaming {
                        streamStatusPill
                    } else if let errorMessage = viewModel.errorMessage {
                        errorBanner(message: errorMessage)
                    }

                    if let proposal = viewModel.readerProposal {
                        VStack(alignment: .leading, spacing: AppSpacing.sm) {
                            Text(proposal.summary).font(AppTypography.body)
                            Text("Nothing changes until you apply this.").font(AppTypography.caption1)
                            HStack {
                                Button("Cancel") { viewModel.cancelReaderProposal() }
                                Spacer()
                                Button("Apply change") { Task { await viewModel.applyReaderProposal() } }
                            }.disabled(viewModel.isStreaming)
                        }.padding(AppSpacing.md)
                    }
                    if let summary = viewModel.committedSummary {
                        Text("Saved: \(summary)").font(AppTypography.footnote).padding(AppSpacing.sm)
                    }

                    EditionDivider()

                    if let thread = viewModel.currentThread {
                        ScrollViewReader { scroll in
                            ScrollView {
                                discussion(thread: thread)
                            }
                            .onChange(of: viewModel.turns.count, initial: true) { _, _ in
                                if let question = viewModel.turns.last(where: { $0.isUser }) {
                                    scroll.scrollTo(question.id, anchor: .top)
                                }
                            }
                        }
                    } else {
                        ScrollView(.vertical, showsIndicators: false) {
                            if viewModel.isLoadingFeed && viewModel.articles.isEmpty {
                                ProgressView("Loading stories…").padding()
                            } else {
                                LiveFeedPeek(articles: viewModel.articles) { article in
                                    guard readerDestination == nil else { return }
                                    readerDestination = ArticleReaderDestination(article: article)
                                }
                                .padding(.top, AppSpacing.sm)
                            }
                        }
                        .refreshable { await viewModel.refreshLiveFeed() }
                    }
                }

            }
            .background(EditionPalette.paper)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    leadingToolbarButton
                }
            }
            .task(id: viewModel.currentThread?.id) { await viewModel.loadInitialFeed() }
            .articleReaderDestination($readerDestination)
        }
    }

    // MARK: - Pieces

    private var navigationTitle: String {
        if let thread = viewModel.currentThread {
            return thread.kind == .article ? "Discuss this story" : "Discussion"
        }
        return "Tune your feed"
    }

    @ViewBuilder
    private var leadingToolbarButton: some View {
        if presentedAsSheet {
            Button("Done") { dismiss() }
                .font(AppTypography.bodyMedium)
                .foregroundStyle(EditionPalette.inkBlue)
        } else if viewModel.currentThread != nil {
            Button {
                HapticService.impact(.light)
                viewModel.goHome()
            } label: {
                HStack(spacing: AppSpacing.xs) {
                    Image(systemName: "chevron.left")
                        .font(AppTypography.navIcon)
                    Text("Tune")
                        .font(AppTypography.bodyMedium)
                }
                .foregroundStyle(EditionPalette.inkBlue)
            }
        }
    }

    private var suggestedChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: AppSpacing.sm) {
                ForEach(Self.suggestedPrompts, id: \.self) { prompt in
                    SuggestedPromptChip(title: prompt) {
                        viewModel.inputText = prompt
                        Task { await viewModel.sendComposerMessage() }
                    }
                }
            }
            .padding(.horizontal, AppSpacing.md)
            .padding(.vertical, AppSpacing.sm)
        }
    }

    private var streamStatusPill: some View {
        HStack(spacing: AppSpacing.sm) {
            ProgressView()
                .scaleEffect(0.8)
                .tint(EditionPalette.inkBlue)
            Text(viewModel.displayedStreamStatus)
                .font(AppTypography.metaCaps)
                .tracking(0.8)
                .textCase(.uppercase)
                .foregroundStyle(EditionPalette.ink60)
        }
        .padding(.horizontal, AppSpacing.md)
        .padding(.vertical, AppSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: AppSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(AppTypography.navIcon)
                .foregroundStyle(EditionPalette.error)
            Text(message)
                .font(AppTypography.bodySmall)
                .foregroundStyle(EditionPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                HapticService.impact(.light)
                viewModel.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(AppTypography.sourceLabel)
                    .foregroundStyle(EditionPalette.ink60)
            }
        }
        .padding(.horizontal, AppSpacing.md)
        .padding(.vertical, AppSpacing.sm)
        .background(EditionPalette.paperSecondary)
    }

    private func discussion(thread: ChatThread) -> some View {
        LazyVStack(alignment: .leading, spacing: AppSpacing.lg) {
            if let articleID = thread.articleID,
               let article = articleFromThread(articleID: articleID, articleTitle: thread.articleTitle) {
                ArticleContextHeader(article: article)
            }
            ForEach(viewModel.turns) { turn in
                if !turn.plainText.isEmpty {
                    VStack(alignment: .leading, spacing: AppSpacing.sm) {
                        Text(turn.isUser ? "You" : "Daily AI")
                            .font(AppTypography.metaCaps)
                            .foregroundStyle(EditionPalette.inkBlue)
                        Text(turn.plainText)
                            .font(turn.isUser ? AppTypography.headline : AppTypography.bodyReading)
                            .foregroundStyle(EditionPalette.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(turn.sources) { source in
                            if let url = source.asNewsArticle.originalSourceURL {
                                Link(source.title, destination: url)
                                    .font(AppTypography.footnote)
                                    .foregroundStyle(EditionPalette.inkBlue)
                            }
                        }
                    }
                    .padding(.horizontal, AppSpacing.md)
                }
            }
        }
        .padding(.bottom, AppSpacing.lg)
    }

    /// Build a minimal NewsArticle stub from thread metadata so the context
    /// header can render even if the originating article isn't in the
    /// current feed list. The full article is only needed for navigation
    /// (which we don't trigger from this context).
    private func articleFromThread(articleID: String, articleTitle: String?) -> NewsArticle? {
        if let inFeed = viewModel.articles.first(where: { $0.id == articleID }) {
            return inFeed
        }
        guard let title = articleTitle else { return nil }
        return NewsArticle(
            id: articleID,
            title: title,
            summary: nil,
            content: nil,
            author: nil,
            source: nil,
            imageURL: nil,
            publishedAt: nil,
            category: nil,
            url: nil
        )
    }
}

#Preview {
    TuneView(
        viewModel: TuneViewModel(),
        selectedTab: .constant(.tune)
    )
}
