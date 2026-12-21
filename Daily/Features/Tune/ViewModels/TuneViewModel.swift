import Foundation
import Combine

@MainActor
final class TuneViewModel: ObservableObject {
    typealias StreamMessage = (String, StreamMessageRequest, String) async throws -> AsyncThrowingStream<StreamingEvent, Error>
    private let authService: AuthService
    private let backendService = BackendService.shared
    private let streamMessage: StreamMessage
    private var discussionEpoch: UInt64 = 0

    @Published var currentThread: ChatThread?
    @Published var turns: [ChatTurn] = []
    @Published var inputText: String = ""
    @Published var isPreparingThread: Bool = false
    @Published var isStreaming: Bool = false
    @Published var streamStatus: String?
    @Published var errorMessage: String?
    @Published var readerProposal: ReaderProposal?
    @Published var committedSummary: String?
    private var proposalSession: UInt64?
    private var proposalMutation: ReaderMutation?
    private var readerSubscriptions = Set<AnyCancellable>()
    private var feedEpoch: UInt64 = 0

    init(
        authService: AuthService? = nil,
        streamMessage: @escaping StreamMessage = { id, request, token in
            try await BackendService.shared.streamChatMessage(threadID: id, request: request, accessToken: token)
        }
    ) {
        self.authService = authService ?? .shared
        self.streamMessage = streamMessage
        self.authService.$currentUser.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.readerProposal = nil
            self.proposalMutation = nil
            self.articles = []
            self.goHome()
            self.isLoadingFeed = false
            self.showSuggestedChips = true
            self.committedSummary = nil
            self.hasLoadedInitialFeed = false
            self.feedEpoch &+= 1
        }.store(in: &readerSubscriptions)
        NotificationCenter.default.publisher(for: .readerPreferencesCommitted)
            .merge(with: NotificationCenter.default.publisher(for: .preferencesChanged))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.currentThread == nil, self.hasLoadedInitialFeed || self.isLoadingFeed else { return }
                self.feedEpoch &+= 1
                self.articles = []
                Task { [weak self] in await self?.refreshLiveFeed() }
            }.store(in: &readerSubscriptions)
    }

    @Published var articles: [NewsArticle] = []
    @Published var showSuggestedChips = true
    @Published var isLoadingFeed = false
    private var hasLoadedInitialFeed = false

    var displayedStreamStatus: String {
        if let streamStatus, !streamStatus.isEmpty { return streamStatus }
        return currentThread == nil ? "Reading your feed…" : "Reading this story…"
    }

    func loadInitialFeed() async {
        guard currentThread == nil, !hasLoadedInitialFeed else { return }
        await refreshLiveFeed()
    }

    func refreshLiveFeed() async {
        guard currentThread == nil, let token = authService.getAccessToken() else { return }
        let session = authService.sessionGeneration
        feedEpoch &+= 1
        let requestEpoch = feedEpoch
        isLoadingFeed = true
        errorMessage = nil
        defer { if requestEpoch == feedEpoch { isLoadingFeed = false } }
        do {
            let response = try await backendService.refreshFeedStatus(accessToken: token, limit: 20)
            guard session == authService.sessionGeneration, requestEpoch == feedEpoch else { return }
            if response.status == .ready {
                articles = response.articles
                hasLoadedInitialFeed = true
            }
            if response.status == .needsReaderReview {
                articles = []
                errorMessage = "Review your imported interests in Personalization settings to continue."
            } else if response.status == .building || response.status == .unavailable {
                errorMessage = "Your feed is not ready yet. Try refreshing again shortly."
            }
        } catch {
            guard !Task.isCancelled, requestEpoch == feedEpoch, session == authService.sessionGeneration else { return }
            errorMessage = "Couldn’t update the feed preview. Pull down to retry."
        }
    }

    // MARK: - Threads

    func goHome() {
        discussionEpoch &+= 1
        currentThread = nil
        turns = []
        inputText = ""
        isStreaming = false
        isPreparingThread = false
        streamStatus = nil
        errorMessage = nil
    }

    @discardableResult
    func startArticleDiscussion(_ article: NewsArticle) async -> Bool {
        guard !isPreparingThread, !isStreaming else { return false }
        guard let token = authService.getAccessToken() else {
            errorMessage = "Sign in to discuss this story."
            return false
        }

        goHome()
        cancelReaderProposal()
        committedSummary = nil
        let session = authService.sessionGeneration
        let epoch = discussionEpoch
        isPreparingThread = true
        defer { if epoch == discussionEpoch { isPreparingThread = false } }

        do {
            let thread = try await backendService.createChatThread(
                CreateThreadRequest(kind: .article, title: article.title, articleID: article.id,
                                    articleTitle: article.title, localDay: nil),
                accessToken: token
            )
            guard session == authService.sessionGeneration, epoch == discussionEpoch else { return false }
            let detail = try await backendService.fetchChatThread(id: thread.id, accessToken: token)
            guard session == authService.sessionGeneration, epoch == discussionEpoch else { return false }
            guard detail.thread.id == thread.id, detail.thread.articleID == article.id else {
                throw URLError(.cannotParseResponse)
            }
            currentThread = detail.thread
            turns = detail.messages
            return true
        } catch {
            guard session == authService.sessionGeneration, epoch == discussionEpoch else { return false }
            errorMessage = "Couldn’t open this discussion. Please try again."
            return false
        }
    }

    func sendComposerMessage() async {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming, !isPreparingThread else { return }
        inputText = ""
        if let thread = currentThread {
            await sendQuestion(text, in: thread)
        } else {
            showSuggestedChips = false
            await prepareReaderProposal(text)
        }
    }

    private func prepareReaderProposal(_ text: String) async {
        guard !isStreaming else { return }
        guard let token = authService.getAccessToken() else {
            inputText = text
            errorMessage = ReaderClientError.authenticationRequired.localizedDescription
            return
        }
        let session = authService.sessionGeneration
        isStreaming = true
        streamStatus = "Preparing a change for your review…"
        errorMessage = nil
        committedSummary = nil
        readerProposal = nil
        defer { isStreaming = false; streamStatus = nil }
        do {
            let base = try await ReaderService.shared.fetch(token: token)
            guard session == authService.sessionGeneration else { return }
            guard !base.needsReview else {
                errorMessage = "Review your imported interests in Personalization settings first."
                inputText = text
                return
            }
            let proposal = try await ReaderService.shared.propose(text: text, base: base, operationID: UUID().uuidString, token: token)
            guard session == authService.sessionGeneration else { return }
            proposalSession = session
            readerProposal = proposal
            proposalMutation = ReaderMutation(baseGeneration: proposal.baseGeneration, baseRevision: proposal.baseRevision, patch: proposal.patch)
        } catch {
            guard session == authService.sessionGeneration else { return }
            if inputText.isEmpty { inputText = text }
            errorMessage = error.localizedDescription
        }
    }

    func cancelReaderProposal() {
        readerProposal = nil
        proposalMutation = nil
    }

    func applyReaderProposal() async {
        guard !isStreaming, let proposal = readerProposal, let mutation = proposalMutation,
              let token = authService.getAccessToken(), proposalSession == authService.sessionGeneration else { return }
        let session = authService.sessionGeneration
        isStreaming = true
        defer { isStreaming = false }
        do {
            _ = try await ReaderService.shared.apply(mutation, token: token)
            guard session == authService.sessionGeneration else { return }
            cancelReaderProposal()
            committedSummary = proposal.summary
            NotificationCenter.default.post(name: .readerPreferencesCommitted, object: nil)
        } catch {
            guard session == authService.sessionGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func sendQuestion(_ text: String, in thread: ChatThread) async {
        guard let token = authService.getAccessToken() else {
            errorMessage = "Sign in to discuss this story."
            inputText = text
            return
        }
        let session = authService.sessionGeneration
        let epoch = discussionEpoch
        let question = ChatTurn.optimisticUser(threadID: thread.id, text: text)
        let answer = ChatTurn.optimisticAssistant(threadID: thread.id)
        turns.append(contentsOf: [question, answer])
        isStreaming = true
        errorMessage = nil
        defer {
            if discussionEpoch == epoch {
                isStreaming = false
                streamStatus = nil
            }
        }
        do {
            let stream = try await streamMessage(thread.id, .init(content: text, intent: nil), token)
            for try await event in stream {
                guard session == authService.sessionGeneration, epoch == discussionEpoch else { return }
                switch event {
                case .error: throw URLError(.badServerResponse)
                case .done(let payload):
                    guard payload.message.threadID == currentThread?.id else { throw URLError(.cannotParseResponse) }
                    handle(event: event, optimisticAssistantID: answer.id)
                    return
                default:
                    handle(event: event, optimisticAssistantID: answer.id)
                }
            }
            throw URLError(.networkConnectionLost)
        } catch {
            guard session == authService.sessionGeneration, epoch == discussionEpoch else { return }
            turns.removeAll { $0.id == answer.id || $0.id == question.id }
            if inputText.isEmpty { inputText = text }
            errorMessage = (error as NSError).code == 409
                ? "Review your preferences before discussing this story."
                : "Couldn’t finish the answer. Please try again."
        }
    }

    private func handle(event: StreamingEvent, optimisticAssistantID: String) {
        switch event {
        case .meta(let payload):
            // A general news question can be routed to a separate chat by the server.
            if payload.thread.id != currentThread?.id { turns = Array(turns.suffix(2)) }
            currentThread = payload.thread
        case .status(let payload):
            streamStatus = payload.label
        case .sectionOpen(let payload):
            appendStreamingBlock(
                optimisticAssistantID: optimisticAssistantID,
                index: payload.index,
                kind: payload.kind,
                heading: payload.heading
            )
        case .sectionDelta(let payload):
            appendStreamingDelta(
                optimisticAssistantID: optimisticAssistantID,
                index: payload.index,
                kind: payload.kind,
                delta: payload.delta
            )
        case .sources(let payload):
            mutateAssistantTurn(id: optimisticAssistantID) { turn in
                turn.sources = payload.sources
            }
        case .followUps(let payload):
            mutateAssistantTurn(id: optimisticAssistantID) { turn in
                turn.followUps = payload.followUps
            }
        case .done(let payload):
            if let index = turns.firstIndex(where: { $0.id == optimisticAssistantID }) {
                turns[index] = payload.message
            }
        case .error, .weightDiff:
            break
        }
    }

    private func appendStreamingBlock(
        optimisticAssistantID: String,
        index: Int,
        kind: AssistantBlockKind,
        heading: String?
    ) {
        mutateAssistantTurn(id: optimisticAssistantID) { turn in
            guard !turn.blocks.contains(where: { $0.id == streamingBlockID(index: index) }) else { return }
            turn.blocks.append(
                AssistantBlock(
                    id: streamingBlockID(index: index),
                    kind: kind,
                    heading: heading,
                    text: "",
                    items: nil
                )
            )
        }
    }

    private func appendStreamingDelta(
        optimisticAssistantID: String,
        index: Int,
        kind: AssistantBlockKind,
        delta: String
    ) {
        mutateAssistantTurn(id: optimisticAssistantID) { turn in
            if !turn.blocks.contains(where: { $0.id == streamingBlockID(index: index) }) {
                turn.blocks.append(
                    AssistantBlock(
                        id: streamingBlockID(index: index),
                        kind: kind,
                        heading: nil,
                        text: "",
                        items: nil
                    )
                )
            }

            if let blockIndex = turn.blocks.firstIndex(where: { $0.id == streamingBlockID(index: index) }) {
                turn.blocks[blockIndex].text = (turn.blocks[blockIndex].text ?? "") + delta
            }
            turn.plainText += delta
        }
    }

    private func mutateAssistantTurn(id: String, _ mutate: (inout ChatTurn) -> Void) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        mutate(&turns[index])
    }

    private func streamingBlockID(index: Int) -> String {
        "stream-\(index)"
    }
}
