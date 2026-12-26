import SwiftUI

// MARK: - Persona Picker Sheet

struct PersonaPickerSheet: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(LocalizationManager.self) private var localization

    @Binding var navigationPath: NavigationPath
    @Binding var isPresented: Bool

    @State private var pendingNavigationTask: Task<Void, Never>?

    private let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DSSpacing.xl) {
                    personaSection(
                        title: localization.t("personas_social"),
                        personas: PersonaStore.socialCompanions
                    )
                    personaSection(
                        title: localization.t("personas_task"),
                        personas: PersonaStore.taskAgents
                    )
                }
                .padding(DSSpacing.md)
            }
            .navigationTitle(localization.t("chats_new_chat"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        cancelPendingNavigation()
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onDisappear {
                cancelPendingNavigation()
            }
            .onChange(of: isPresented) { _, presented in
                if !presented {
                    pendingNavigationTask?.cancel()
                }
            }
        }
    }

    private func cancelPendingNavigation() {
        pendingNavigationTask?.cancel()
        pendingNavigationTask = nil
    }

    private func personaSection(title: String, personas: [Persona]) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            Text(title)
                .font(DSTypography.headline)
                .padding(.leading, DSSpacing.xs)

            LazyVGrid(columns: columns, spacing: DSSpacing.sm) {
                ForEach(personas) { persona in
                    PersonaPickerCell(
                        persona: persona,
                        localization: localization,
                        onTap: {
                            scheduleNavigation(for: persona)
                        }
                    )
                }
            }
        }
    }

    private func scheduleNavigation(for persona: Persona) {
        cancelPendingNavigation()
        let session = chatStore.getOrCreateSession(for: persona.id)
        let sessionId = session.id
        let dest = ChatDestination(sessionId: sessionId, persona: persona)
        isPresented = false

        // Brief delay lets sheet dismiss before navigation; guarded against dismissal or session removal.
        pendingNavigationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !isPresented else { return }
            guard chatStore.sessions.contains(where: { $0.id == sessionId }) else { return }
            navigationPath.append(dest)
            pendingNavigationTask = nil
        }
    }
}

// MARK: - Persona Picker Cell

private struct PersonaPickerCell: View {
    let persona: Persona
    let localization: LocalizationManager
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: DSSpacing.xs) {
                ZStack {
                    Circle()
                        .fill(persona.accentColor.opacity(0.18))
                        .frame(width: 56, height: 56)
                    Circle()
                        .strokeBorder(persona.accentColor.opacity(0.4), lineWidth: 1.5)
                        .frame(width: 56, height: 56)
                    Text(String(persona.name.prefix(1)))
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(persona.accentColor)
                }

                Text(persona.localizedName(language: localization.uiLanguage))
                    .font(DSTypography.caption1)
                    .lineLimit(1)

                Text(
                    persona.localizedPersonality(language: localization.uiLanguage)
                        .components(separatedBy: ",").first?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                )
                .font(DSTypography.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DSSpacing.sm)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: DSRadius.md))
        }
        .buttonStyle(.plain)
    }
}
