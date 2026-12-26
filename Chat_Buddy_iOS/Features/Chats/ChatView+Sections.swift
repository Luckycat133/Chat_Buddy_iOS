import SwiftUI

// MARK: - Sections & Export

extension ChatView {
    var searchBar: some View {
        HStack(spacing: DSSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(localization.t("search_placeholder"), text: $searchQuery)
                .font(DSTypography.body)
                .submitLabel(.search)
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, DSSpacing.md)
        .padding(.vertical, DSSpacing.sm)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.3)
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: DSSpacing.sm) {
                    if messages.isEmpty {
                        emptyHint
                    }
                    ForEach(messages) { msg in
                        MessageBubble(
                            message: msg,
                            messages: allMessages,
                            polls: session?.polls ?? [],
                            persona: persona,
                            sessionId: sessionId,
                            onQuote: { quoted in viewModel.quotedMessageId = quoted.id },
                            onDelete: { msgId in chatStore.deleteMessage(id: msgId, in: sessionId) },
                            onForward: { msg in forwardingMessage = msg },
                            onVotePoll: { pollId, optionId in
                                _ = chatStore.votePoll(in: sessionId, pollId: pollId, optionId: optionId)
                            },
                            onTranslate: { msg in translatingMessage = msg }
                        )
                        .id(msg.id)
                    }
                    if viewModel.isTyping {
                        TypingIndicator(persona: persona)
                            .id("typing")
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, DSSpacing.md)
                .padding(.vertical, DSSpacing.sm)
            }
            .onChange(of: messages.count) {
                withAnimation(.spring(response: 0.3)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: viewModel.isTyping) {
                if viewModel.isTyping {
                    withAnimation(.spring(response: 0.3)) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: scrollToMessageId) { _, newId in
                if let id = newId {
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                    scrollToMessageId = nil
                }
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    var emptyHint: some View {
        VStack(spacing: DSSpacing.md) {
            Circle()
                .fill(persona.accentColor.opacity(0.12))
                .frame(width: 80, height: 80)
                .overlay(
                    Circle()
                        .strokeBorder(persona.accentColor.opacity(0.25), lineWidth: 1.5)
                )
                .overlay(
                    Text(String(persona.name.prefix(1)))
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(persona.accentColor)
                )

            VStack(spacing: DSSpacing.xxs) {
                Text(persona.localizedName(language: localization.uiLanguage))
                    .font(DSTypography.title3)
                HStack(spacing: 4) {
                    Text(currentMood.emoji)
                    Text(currentMood.localizedLabel(isZh: isZhUI))
                        .foregroundStyle(.secondary)
                }
                .font(DSTypography.caption1)
                Text(persona.localizedPersonality(language: localization.uiLanguage))
                    .font(DSTypography.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DSSpacing.xxl)

                if currentScore > 0 {
                    HStack(spacing: DSSpacing.xs) {
                        Image(systemName: "heart.fill")
                            .foregroundStyle(currentLevel.color)
                        Text(currentLevel.localizedLabel(isZh: isZhUI))
                            .foregroundStyle(currentLevel.color)
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text("\(currentScore)/100")
                            .foregroundStyle(.secondary)
                    }
                    .font(DSTypography.caption2)
                    .padding(.top, DSSpacing.xxs)
                }
            }
        }
        .padding(.vertical, DSSpacing.xxxl)
    }

    private enum ExportFormatters {
        static let exportDate: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter
        }()

        static let messageTime: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return formatter
        }()
    }

    var exportText: String {
        let personaName = persona.localizedName(language: localization.uiLanguage)
        let exportDate = ExportFormatters.exportDate.string(from: Date())
        let timeFormatter = ExportFormatters.messageTime
        var lines: [String] = []
        lines.reserveCapacity(allMessages.count + 3)
        lines.append("Chat with \(personaName)")
        lines.append("Exported on \(exportDate)")
        lines.append("")
        for msg in allMessages {
            let sender = msg.role == .user ? "You" : personaName
            let time = timeFormatter.string(from: msg.timestamp)
            lines.append("[\(time)] \(sender): \(msg.content)")
        }
        return lines.joined(separator: "\n")
    }
}
