import SwiftUI

/// Individual chat conversation screen
struct ChatView: View {
    @Environment(ChatStore.self) var chatStore
    @Environment(APIConfigStore.self) private var apiConfigStore
    @Environment(LocalizationManager.self) var localization
    @Environment(AffinityService.self) private var affinityService
    @Environment(BookmarkService.self) private var bookmarkService
    @Environment(DraftService.self) private var draftService
    @Environment(AccentColorManager.self) private var accentManager
    @Environment(BackgroundStore.self) private var backgroundStore
    @Environment(ThemeManager.self) private var themeManager
    @Environment(SocialService.self) private var socialService
    @Environment(MemoryService.self) private var memoryService
    @Environment(ToolExecutorService.self) private var toolExecutorService

    let sessionId: String
    let persona: Persona
    let initialFocusMessageId: String?

    init(sessionId: String, persona: Persona, initialFocusMessageId: String? = nil) {
        self.sessionId = sessionId
        self.persona = persona
        self.initialFocusMessageId = initialFocusMessageId
    }

    @State var viewModel = ChatViewModel()
    @State private var showClearAlert = false
    @State private var showBookmarks = false
    @State private var showSearch = false
    @State var searchQuery = ""
    @State var scrollToMessageId: String? = nil
    @State private var showGift = false
    @State private var showRedPacket = false
    @State private var showGame = false
    @State private var gameType: GameType = .rps
    @State private var showMemories = false
    @State private var showGroupDetails = false
    @State var forwardingMessage: ChatMessage? = nil
    @State private var showStickers = false
    @State var translatingMessage: ChatMessage? = nil

    enum GameType { case rps, numberGuess, trivia, idiom }

    var session: ChatSession? { chatStore.session(id: sessionId) }
    var allMessages: [ChatMessage] { session?.displayMessages ?? [] }
    private var isGroup: Bool { session?.isGroup ?? false }
    private var groupPersonas: [Persona] {
        (session?.personaIds ?? [persona.id]).compactMap { PersonaStore.persona(byId: $0) }
    }
    private var groupTitle: String {
        guard let sess = session else { return persona.localizedName(language: localization.uiLanguage) }
        if let name = sess.groupName, !name.isEmpty { return name }
        if sess.isGroup { return groupPersonas.map { $0.name }.joined(separator: ", ") }
        return persona.localizedName(language: localization.uiLanguage)
    }
    var messages: [ChatMessage] {
        if showSearch && !searchQuery.isEmpty {
            return chatStore.searchMessages(query: searchQuery, in: sessionId)
        }
        return allMessages
    }
    private var quotedMessage: ChatMessage? {
        guard let id = viewModel.quotedMessageId else { return nil }
        return allMessages.first { $0.id == id }
    }
    private var quotedSenderName: String {
        guard let q = quotedMessage else { return "" }
        if q.role == .user { return "You" }
        if let pid = q.speakingPersonaId, let p = PersonaStore.persona(byId: pid) {
            return p.localizedName(language: localization.uiLanguage)
        }
        return persona.localizedName(language: localization.uiLanguage)
    }
    private var quotedAccentColor: Color {
        guard let q = quotedMessage else { return accentManager.currentColor }
        if q.role == .user { return accentManager.currentColor }
        if let pid = q.speakingPersonaId { return PersonaStore.colorMap[pid] ?? persona.accentColor }
        return persona.accentColor
    }
    var currentMood: MoodService.Mood { MoodService.currentMood(for: persona) }
    var isZhUI: Bool { localization.uiLanguage.resolved == .zh }
    var currentScore: Int { affinityService.score(for: persona.id) }
    var currentLevel: AffinityLevel { affinityService.level(for: persona.id) }
    private var resolvedAnimation: AnimatedBackground {
        if themeManager.animationIntensity == .none { return .none }
        return backgroundStore.resolvedAnimation(for: sessionId)
    }

    private func scheduleUIFeedback(delay: TimeInterval, action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            action()
        }
    }

    var body: some View {
        ZStack {
            // Animated wallpaper layer (gradient + optional particles)
            AnimatedBackgroundView(
                preset: backgroundStore.resolvedPreset(for: sessionId),
                animation: resolvedAnimation
            )

            VStack(spacing: 0) {
            // In-chat search bar
            if showSearch {
                searchBar
            }

            messageList

            // Error banner
            if let error = viewModel.errorMessage {
                Text(error)
                    .font(DSTypography.caption1)
                    .foregroundStyle(.white)
                    .padding(DSSpacing.xs)
                    .frame(maxWidth: .infinity)
                    .background(Color.red.opacity(0.85))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            MessageInputView(
                text: $viewModel.inputText,
                placeholder: localization.t("chat_input_placeholder"),
                isDisabled: viewModel.isTyping,
                onSend: send,
                quotedMessage: quotedMessage,
                quotedSenderName: quotedSenderName,
                quotedAccentColor: quotedAccentColor,
                onClearQuote: { viewModel.quotedMessageId = nil },
                onStickerTap: { showStickers = true }
            )
            } // end inner VStack
        } // end ZStack
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    showBookmarks = true
                } label: {
                    Image(systemName: bookmarkService.bookmarks.contains { $0.sessionId == sessionId } ? "bookmark.fill" : "bookmark")
                }
            }
            ToolbarItem(placement: .principal) {
                if isGroup {
                    // Group chat: show title + member count + stacked mini avatars
                    VStack(spacing: 1) {
                        Text(groupTitle)
                            .font(DSTypography.headline)
                            .lineLimit(1)
                        HStack(spacing: 3) {
                            Image(systemName: "person.2.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                            Text("\(groupPersonas.count) " + localization.t("chats_group_members"))
                                .font(DSTypography.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    // 1v1 chat: show persona name + mood + affinity
                    VStack(spacing: 1) {
                        Text(persona.localizedName(language: localization.uiLanguage))
                            .font(DSTypography.headline)
                        HStack(spacing: 4) {
                            Text(currentMood.emoji)
                            Text(currentMood.localizedLabel(isZh: isZhUI))
                                .foregroundStyle(.secondary)
                            if currentScore > 0 {
                                Text("·").foregroundStyle(.tertiary)
                                Text(currentLevel.localizedLabel(isZh: isZhUI))
                                    .foregroundStyle(currentLevel.color)
                            }
                        }
                        .font(DSTypography.caption2)
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showGift = true
                    } label: {
                        Label(localization.t("gift_title"), systemImage: "gift.fill")
                    }

                    Button {
                        showRedPacket = true
                    } label: {
                        Label(isZhUI ? "红包" : "Red Packet", systemImage: "yensign.circle.fill")
                    }

                    Menu {
                        Button {
                            gameType = .rps
                            showGame = true
                        } label: {
                            Label(localization.t("game_rps"), systemImage: "hand.raised.fill")
                        }
                        Button {
                            gameType = .numberGuess
                            showGame = true
                        } label: {
                            Label(localization.t("game_number"), systemImage: "number.circle.fill")
                        }
                        Button {
                            gameType = .trivia
                            showGame = true
                        } label: {
                            Label(isZhUI ? "问答挑战" : "Trivia Quiz", systemImage: "brain.head.profile")
                        }
                        Button {
                            gameType = .idiom
                            showGame = true
                        } label: {
                            Label(isZhUI ? "成语接龙" : "Idiom Chain", systemImage: "text.book.closed.fill")
                        }
                    } label: {
                        Label(localization.t("game_title"), systemImage: "gamecontroller.fill")
                    }

                    Divider()

                    Button {
                        withAnimation { showSearch.toggle() }
                        if !showSearch { searchQuery = "" }
                    } label: {
                        Label(localization.t("search_messages"), systemImage: "magnifyingglass")
                    }

                    ShareLink(item: exportText) {
                        Label(localization.t("chat_export"), systemImage: "square.and.arrow.up")
                    }

                    NavigationLink {
                        BackgroundPickerView(sessionId: sessionId)
                    } label: {
                        Label(localization.t("background_title"), systemImage: "photo.fill")
                    }

                    Button {
                        showMemories = true
                    } label: {
                        Label(localization.t("memories_title"), systemImage: "brain.head.profile")
                    }

                    if isGroup {
                        Button {
                            showGroupDetails = true
                        } label: {
                            Label(isZhUI ? "群聊详情" : "Group Details", systemImage: "person.2.crop.square.stack")
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        showClearAlert = true
                    } label: {
                        Label(localization.t("chat_clear"), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .alert(localization.t("chat_clear"), isPresented: $showClearAlert) {
            Button(role: .destructive) {
                chatStore.clearMessages(in: sessionId)
                viewModel.errorMessage = nil
            } label: {
                Text(localization.t("chat_clear_confirm"))
            }
            Button(role: .cancel) {} label: {
                Text(localization.t("cancel"))
            }
        } message: {
            Text(localization.t("chat_clear_message"))
        }
        .sheet(isPresented: $showBookmarks) {
            BookmarksSheet(sessionId: sessionId) { bookmark in
                showBookmarks = false
                scheduleUIFeedback(delay: 0.3) {
                    scrollToMessageId = bookmark.messageId
                }
            }
        }
        .sheet(isPresented: $showGift) {
            GiftPanelView(sessionId: sessionId, persona: persona)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showRedPacket) {
            RedPacketSheet { amount, blessing in
                guard socialService.spendPoints(amount) else {
                    viewModel.errorMessage = isZhUI ? "积分不足，无法发送红包" : "Not enough points to send red packet"
                    return
                }
                let message = blessing.isEmpty
                    ? (isZhUI ? "恭喜发财" : "Best wishes")
                    : blessing
                chatStore.appendMessage(
                    ChatMessage(role: .user, content: "[RED_PACKET:\(amount):\(message)]"),
                    to: sessionId
                )
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showGame) {
            switch gameType {
            case .rps:         RockPaperScissorsView()
            case .numberGuess: NumberGuessView()
            case .trivia:
                TriviaQuizView { score, total in
                    chatStore.appendMessage(
                        ChatMessage(role: .user, content: "[GAME:TRIVIA:\(score)/\(total)]"),
                        to: sessionId
                    )
                }
            case .idiom:
                IdiomChainView { result, rounds in
                    chatStore.appendMessage(
                        ChatMessage(role: .user, content: "[GAME:IDIOM:\(result):\(rounds)]"),
                        to: sessionId
                    )
                }
            }
        }
        .sheet(isPresented: $showMemories) {
            MemoriesView(personaId: persona.id)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showGroupDetails) {
            NavigationStack {
                GroupDetailsView(sessionId: sessionId)
            }
        }
        .sheet(item: $forwardingMessage) { message in
            ForwardMessageSheet(message: message, sourceSessionId: sessionId) { targetIds in
                chatStore.forwardMessage(message, to: targetIds, sourceSessionId: sessionId)
            }
        }
        .sheet(item: $translatingMessage) { message in
            TranslationCompareView(sourceText: message.content) {
                translatingMessage = nil
            }
        }
        .sheet(isPresented: $showStickers) {
            StickerPickerView(
                personaId: persona.id,
                onSelect: { sticker in
                    viewModel.inputText += sticker
                    showStickers = false
                },
                onDismiss: { showStickers = false }
            )
            .presentationDetents([.medium])
        }
        .onAppear {
            if let draft = draftService.draft(for: sessionId) {
                viewModel.inputText = draft.text
                viewModel.quotedMessageId = draft.quotedMessageId
            }
            if let initialFocusMessageId {
                scrollToMessageId = initialFocusMessageId
            }
            // Proactive greeting
            let lastDate = allMessages.last?.timestamp
            let isZhUI = localization.uiLanguage.resolved == .zh
            if let greeting = GreetingService.checkWindowOpenGreeting(
                lastMessageDate: lastDate,
                personaId: persona.id,
                isZh: isZhUI
            ) {
                let greetMsg = ChatMessage(role: .assistant, content: greeting)
                chatStore.appendMessage(greetMsg, to: sessionId)
            }
        }
        .task(id: viewModel.inputText) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if viewModel.inputText.isEmpty {
                draftService.clear(for: sessionId)
            } else {
                draftService.save(
                    text: viewModel.inputText,
                    quotedMessageId: viewModel.quotedMessageId,
                    for: sessionId
                )
            }
        }
    }

    // MARK: - Actions

    private func send() {
        guard let session else { return }
        if session.isGroup {
            viewModel.sendGroupMessage(
                sessionId: session.id,
                groupPersonaIds: session.personaIds,
                chatStore: chatStore,
                primaryPersona: persona,
                apiConfigStore: apiConfigStore,
                localization: localization,
                affinityService: affinityService,
                draftService: draftService,
                socialService: socialService,
                memoryService: memoryService,
                toolExecutor: toolExecutorService
            )
        } else {
            viewModel.sendMessage(
                sessionId: session.id,
                chatStore: chatStore,
                persona: persona,
                apiConfigStore: apiConfigStore,
                localization: localization,
                affinityService: affinityService,
                draftService: draftService,
                socialService: socialService,
                memoryService: memoryService,
                toolExecutor: ToolExecutorService.shouldUseTool(for: persona) ? toolExecutorService : nil
            )
        }
    }
}
