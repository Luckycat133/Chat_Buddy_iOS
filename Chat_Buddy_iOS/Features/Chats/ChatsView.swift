import SwiftUI

// MARK: - Navigation Destination

struct ChatDestination: Hashable {
    let sessionId: String
    /// Primary persona for title/toolbar rendering. In group chats, this is the first member.
    let persona: Persona

    func hash(into hasher: inout Hasher) { hasher.combine(sessionId) }
    static func == (lhs: ChatDestination, rhs: ChatDestination) -> Bool { lhs.sessionId == rhs.sessionId }
}

// MARK: - Chats Root View

/// Chat list — supports both 1v1 and group sessions.
struct ChatsView: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(LocalizationManager.self) private var localization

    @State private var showPersonaPicker = false
    @State private var showGroupPicker = false
    @State private var navigationPath = NavigationPath()
    @State private var sessionToDelete: ChatSession?

    private var pinnedSessions: [ChatSession] { chatStore.sessions.filter { $0.isPinned } }
    private var unpinnedSessions: [ChatSession] { chatStore.sessions.filter { !$0.isPinned } }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if chatStore.sessions.isEmpty { emptyState } else { sessionList }
            }
            .navigationTitle(localization.t("nav_chats"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showPersonaPicker = true
                        } label: {
                            Label(localization.t("chats_new_chat"), systemImage: "person.crop.circle.badge.plus")
                        }
                        Button {
                            showGroupPicker = true
                        } label: {
                            Label(localization.t("chats_new_group"), systemImage: "person.3.fill")
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                }
            }
            .navigationDestination(for: ChatDestination.self) { dest in
                ChatView(sessionId: dest.sessionId, persona: dest.persona)
            }
            .sheet(isPresented: $showPersonaPicker) {
                PersonaPickerSheet(navigationPath: $navigationPath, isPresented: $showPersonaPicker)
            }
            .sheet(isPresented: $showGroupPicker) {
                GroupPickerSheet(navigationPath: $navigationPath, isPresented: $showGroupPicker)
            }
            .alert(localization.t("chats_delete_confirm_title"), isPresented: .init(
                get: { sessionToDelete != nil },
                set: { if !$0 { sessionToDelete = nil } }
            )) {
                Button(localization.t("chats_delete"), role: .destructive) {
                    if let session = sessionToDelete {
                        withAnimation { chatStore.deleteSession(session) }
                        sessionToDelete = nil
                    }
                }
                Button(localization.t("cancel"), role: .cancel) {
                    sessionToDelete = nil
                }
            } message: {
                Text(localization.t("chats_delete_confirm_message"))
            }
        }
    }

    // MARK: - Session List

    private var sessionList: some View {
        ScrollView {
            LazyVStack(spacing: DSSpacing.xxs) {
                // Pinned section
                if !pinnedSessions.isEmpty {
                    sectionHeader(localization.t("chats_pinned"), systemImage: "pin.fill")
                    ForEach(pinnedSessions) { session in
                        if let persona = PersonaStore.persona(byId: session.primaryPersonaId) {
                            sessionRow(session: session, persona: persona)
                        }
                    }
                }
                // Unpinned section
                ForEach(unpinnedSessions) { session in
                    if let persona = PersonaStore.persona(byId: session.primaryPersonaId) {
                        sessionRow(session: session, persona: persona)
                    }
                }
            }
            .padding(.horizontal, DSSpacing.md)
            .padding(.vertical, DSSpacing.sm)
        }
    }

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        HStack(spacing: DSSpacing.xs) {
            Image(systemName: systemImage)
                .font(.caption)
            Text(title)
                .font(DSTypography.caption1.weight(.semibold))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DSSpacing.xs)
        .padding(.top, DSSpacing.sm)
    }

    private func sessionRow(session: ChatSession, persona: Persona) -> some View {
        let personas = session.personaIds.compactMap { PersonaStore.persona(byId: $0) }
        return ChatSessionRow(
            session: session,
            personas: personas.isEmpty ? [persona] : personas,
            localization: localization
        )
        .contentShape(Rectangle())
        .onTapGesture {
            navigationPath.append(ChatDestination(sessionId: session.id, persona: persona))
        }
        .contextMenu {
            if session.isPinned {
                Button { chatStore.unpinSession(id: session.id) } label: {
                    Label(localization.t("chat_unpin"), systemImage: "pin.slash")
                }
            } else {
                Button { chatStore.pinSession(id: session.id) } label: {
                    Label(localization.t("chat_pin"), systemImage: "pin")
                }
            }
            Divider()
            Button(role: .destructive) {
                sessionToDelete = session
            } label: {
                Label(localization.t("chats_delete"), systemImage: "trash")
            }
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: DSSpacing.lg) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 52))
                .foregroundStyle(.secondary.opacity(0.5))

            VStack(spacing: DSSpacing.xs) {
                Text(localization.t("chats_empty_title"))
                    .font(DSTypography.title3)
                Text(localization.t("chats_empty_desc"))
                    .font(DSTypography.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                showPersonaPicker = true
            } label: {
                Label(localization.t("chats_new_chat"), systemImage: "plus")
                    .padding(.horizontal, DSSpacing.lg)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(DSSpacing.xxl)
        .frame(maxHeight: .infinity)
    }
}

// MARK: - Chat Session Row

private struct ChatSessionRow: View {
    let session: ChatSession
    let personas: [Persona]
    let localization: LocalizationManager

    /// Display title: group name → joined persona names → single persona name
    private var displayTitle: String {
        if let name = session.groupName, !name.isEmpty { return name }
        return personas.map { $0.name }.joined(separator: ", ")
    }

    var body: some View {
        GlassCard(cornerRadius: DSRadius.md) {
            HStack(spacing: DSSpacing.sm) {
                SessionAvatarView(personas: personas, size: 48)

                VStack(alignment: .leading, spacing: DSSpacing.xxxs) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(displayTitle)
                            .font(DSTypography.headline)
                            .lineLimit(1)
                        if session.isGroup {
                            Image(systemName: "person.2.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if session.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(relativeTime(session.updatedAt))
                            .font(DSTypography.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(session.lastMessage?.content ?? localization.t("chats_no_messages"))
                        .font(DSTypography.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(DSSpacing.sm)
        }
    }

    private func relativeTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return DateFormatter.chatTime.string(from: date) }
        if calendar.isDateInYesterday(date) { return localization.t("chats_yesterday") }
        return DateFormatter.shortDate.string(from: date)
    }
}
