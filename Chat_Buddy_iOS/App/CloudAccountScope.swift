import Foundation
import SwiftData
import os

private nonisolated struct AccountDeleteRequest: Codable, Sendable {
    let confirmation: String
}

private nonisolated struct AccountDeleteReceipt: Decodable, Sendable {
    let ok: Bool
    let deletionStartedAt: Date
}

public nonisolated final class CloudAccountLifetime: Sendable {
    private let active = OSAllocatedUnfairLock(initialState: true)

    var isActive: Bool { active.withLock { $0 } }

    func end() {
        active.withLock { $0 = false }
    }

    func check() throws {
        try Task.checkCancellation()
        guard isActive else { throw CancellationError() }
    }
}

extension Optional where Wrapped == CloudAccountLifetime {
    nonisolated var isScopeActive: Bool {
        self?.isActive != false
    }

    @MainActor
    func ifActive<T>(
        fallback: T,
        _ operation: @MainActor () -> T,
    ) -> T {
        guard isScopeActive else { return fallback }
        return operation()
    }

    @MainActor
    func performIfActive<T>(
        _ operation: @MainActor () throws -> T,
    ) throws -> T {
        try self?.check()
        return try operation()
    }

    @MainActor
    func readIfActive<T>(
        in context: ModelContext,
        fallback: T,
        _ operation: @MainActor (ModelContext) -> T,
    ) -> T {
        guard isScopeActive else { return fallback }
        return operation(context)
    }

    @MainActor
    func performChecked<T>(
        in context: ModelContext,
        _ operation: @MainActor (ModelContext) throws -> T,
    ) throws -> T {
        try self?.check()
        return try operation(context)
    }
}

/// Generation-scoped weak binding from a feature ViewModel to `CloudAppState`.
/// Automatically detaches as soon as `CloudAppState.sessionGeneration` rotates
/// on sign-out, revocation, account deletion, or account switch.
@MainActor
struct CloudSessionBinding {
    private weak var boundApp: CloudAppState?
    private(set) var generation: UUID?

    var app: CloudAppState? {
        guard let boundApp, boundApp.isCurrentGeneration(generation) else { return nil }
        return boundApp
    }

    mutating func bindIfNeeded(_ app: CloudAppState) {
        guard generation == nil else { return }
        boundApp = app
        generation = app.sessionGeneration
    }
}

@MainActor
struct CloudAccountScope {
    let accountId: String?
    let lifetime = CloudAccountLifetime()
    let container: ModelContainer
    let http: HTTPClient
    let authService: AuthService
    let realtime: RealtimeClient
    let sync: SyncCoordinator
    let outbox: OutboxStore
    let cursorStore: SyncCursorStore
    let actors: ActorRepository
    let conversations: ConversationRepository
    let moments: MomentsRepository
    let contacts: ContactsRepository
    let weather: WeatherCapability
    let search: SearchCapability
    let calendarCoordinator: ClientActionCoordinator

    var isAuthenticatedActive: Bool {
        accountId != nil && lifetime.isActive
    }

    init(
        accountId: String?,
        container: ModelContainer,
        environment: AppEnvironment,
        auth: AuthSession,
        urlSession: URLSession?,
    ) {
        self.accountId = accountId
        self.container = container
        let context = ModelContext(container)
        let lifetime = self.lifetime
        let client = HTTPClient(
            environment: environment,
            session: auth,
            urlSession: urlSession ?? URLSession(configuration: .ephemeral),
            lifetime: lifetime,
            accountId: accountId,
            ownsURLSession: urlSession == nil,
        )
        http = client
        authService = AuthService(auth: auth, http: client, lifetime: lifetime)
        realtime = RealtimeClient(environment: environment, session: auth, onEvent: { _ in }, onGap: {})
        let cursor = SyncCursorStore(context: context)
        let mutations = OutboxStore(context: context)
        cursorStore = cursor
        outbox = mutations
        let conversationRepository = ConversationRepository(
            http: client,
            context: context,
            outbox: mutations,
            accountIdProvider: { lifetime.isActive ? accountId : nil },
            lifetime: lifetime,
        )
        conversations = conversationRepository
        sync = SyncCoordinator(
            http: client,
            context: context,
            cursorStore: cursor,
            outbox: mutations,
            flushOutbox: {
                do {
                    _ = try await conversationRepository.flushOutbox()
                } catch {
                    CloudLogger.sync.notice("outbox flush failed: \(String(describing: error), privacy: .private)")
                }
            },
            lifetime: lifetime,
        )
        actors = ActorRepository(http: client, context: context, lifetime: lifetime)
        moments = MomentsRepository(http: client, context: context, lifetime: lifetime)
        contacts = ContactsRepository(http: client, context: context, lifetime: lifetime)
        weather = WeatherCapability(http: client)
        search = SearchCapability(http: client)
        calendarCoordinator = ClientActionCoordinator(http: client, calendar: CalendarCapability())
    }

    func activateHandlers(
        onEvent: @escaping @Sendable (RealtimeClient.RealtimeEvent, CloudAccountLifetime) async -> Void,
        onGap: @escaping @Sendable (CloudAccountLifetime) async -> Void,
        onRevoked: @escaping @Sendable (CloudAccountLifetime) async -> Void,
    ) async {
        let lifetime = self.lifetime
        await realtime.setHandlers(
            onEvent: { event in await onEvent(event, lifetime) },
            onGap: { await onGap(lifetime) },
        )
        await authService.setRevocationHandler { _ in
            await onRevoked(lifetime)
        }
        await authService.installUnauthorizedHandler(on: http)
    }

    func resolvePostSyncStage() async throws -> CloudAppState.BootStage {
        let resume = try await http.get(Endpoints.onboardingState, as: OnboardingStatePayload.self)
        try lifetime.check()
        return OnboardingGate.shouldResumeOnboarding(resume) ? .onboarding : .ready
    }

    func requestAccountDeletion() async -> Bool {
        do {
            let receipt = try await http.send(
                Endpoints.accountDelete,
                method: "POST",
                body: AccountDeleteRequest(confirmation: "delete my account"),
                as: AccountDeleteReceipt.self,
            )
            return receipt.ok
        } catch {
            return false
        }
    }

    /// Reads the cached display title for a conversation or direct counterpart
    /// within the active account scope using a fresh `ModelContext` so sibling
    /// writes are immediately visible and `CloudAccountScope` never retains a
    /// bare `ModelContext` across `nonisolated deinit` teardown.
    func cachedConversationTitle(conversationId: String) -> String? {
        guard isAuthenticatedActive else { return nil }
        let context = ModelContext(container)
        do {
            if try SyncTombstoneBook.conversationDeletedAt(conversationId, in: context) != nil {
                return nil
            }
        } catch {
            return nil
        }
        if let conversation = try? CachedEntityStore.fetchConversation(id: conversationId, in: context),
           let name = conversation.publicName,
           !name.isEmpty {
            return name
        }
        return (try? CachedEntityStore.fetchActor(id: conversationId, in: context))?.publicName
    }

    func stop() async {
        lifetime.end()
        await http.invalidate()
        await realtime.pause()
    }
}
