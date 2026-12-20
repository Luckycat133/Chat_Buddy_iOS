import Combine
import Foundation
import SwiftData
import SwiftUI
import os

private nonisolated struct DevSignInBody: Codable, Sendable {
    let displayName: String
}

/// Cloud-first app state owning `BootStage`, `sessionGeneration`, tab routing,
/// and active `CloudAccountScope` transitions.
@MainActor
public final class CloudAppState: ObservableObject {
    public enum BootStage: String, Sendable, Equatable {
        case loading
        case unauthenticated
        case onboarding
        case ready
        case offline
    }

    public enum AccountDeletion: Sendable, Equatable {
        case idle
        case submitting
        case requestFailed
        case pendingServerDeletion
        case localCleanupFailed
    }

    @Published public private(set) var stage: BootStage = .loading
    @Published public private(set) var environment: AppEnvironment
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var lastRealtimeEvent: RealtimeClient.RealtimeEvent?
    @Published public var selectedTab: CloudAppTab = CloudAppTab.defaultTab {
        didSet {
            deviceSettings.write(.lastSelectedTab, value: selectedTab.rawValue)
        }
    }
    @Published public var pendingDeepLink: DeepLinkRouter.PendingRoute?
    @Published public private(set) var accountDeletion: AccountDeletion = .idle
    @Published public private(set) var sessionGeneration = UUID()
    @Published private(set) var archiveMergeRevision = UUID()

    public var container: ModelContainer { scope.container }
    public let auth: AuthSession
    public var http: HTTPClient { scope.http }
    public var realtime: RealtimeClient { scope.realtime }
    public var sync: SyncCoordinator { scope.sync }
    public var actors: ActorRepository { scope.actors }
    public var conversations: ConversationRepository { scope.conversations }
    public var moments: MomentsRepository { scope.moments }
    public var contacts: ContactsRepository { scope.contacts }
    public let calendar: CalendarCapability
    public var weather: WeatherCapability { scope.weather }
    public var search: SearchCapability { scope.search }
    public var calendarCoordinator: ClientActionCoordinator { scope.calendarCoordinator }
    public let push: PushNotificationService
    public let router = DeepLinkRouter()
    public var outbox: OutboxStore { scope.outbox }
    public var cursorStore: SyncCursorStore { scope.cursorStore }
    public let legacyImporter: LegacyImporter
    public let deviceSettings: DeviceSettingsStore

    private let logger = CloudLogger.auth
    private let unauthenticatedContainer: ModelContainer
    private let makeAccountContainer: (String) throws -> ModelContainer
    private let urlSession: URLSession?
    private let enablePush: Bool
    private let enableRealtime: Bool
    private var scope: CloudAccountScope
    private var changingSession = false
    private var revocationPending = false
    private var pushBootstrapped = false
    private var pendingPushRoute: PushRoute?
    private var syncTask: Task<Void, Never>?

    /// Non-isolated teardown on purpose — see `LegacyImporter.nonisolated deinit`
    /// (isolated deinit + release from an async frame = double free).
    nonisolated deinit {}

    public convenience init(
        environment: AppEnvironment = .resolve(),
        container: ModelContainer? = nil,
    ) throws {
        let deviceContainer = try container ?? ModelContainerFactory.makeDeviceSettings()
        try self.init(
            environment: environment,
            auth: AuthSession(environment: environment),
            deviceContainer: deviceContainer,
            makeAccountContainer: { accountId in
                try ModelContainerFactory.makeAccountStore(
                    namespace: "\(environment.bundleIdentifier)\u{0}\(environment.apiBaseURL.absoluteString)",
                    accountId: accountId,
                )
            },
        )
    }

    init(
        environment: AppEnvironment,
        auth: AuthSession,
        deviceContainer: ModelContainer,
        urlSession: URLSession? = nil,
        enablePush: Bool = true,
        enableRealtime: Bool = true,
        makeAccountContainer: @escaping (String) throws -> ModelContainer,
    ) throws {
        self.environment = environment
        self.auth = auth
        self.urlSession = urlSession
        self.enablePush = enablePush
        self.enableRealtime = enableRealtime
        self.makeAccountContainer = makeAccountContainer
        let signedOut = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        self.unauthenticatedContainer = signedOut
        self.scope = CloudAccountScope(
            accountId: nil,
            container: signedOut,
            environment: environment,
            auth: auth,
            urlSession: urlSession,
        )
        self.deviceSettings = DeviceSettingsStore(context: ModelContext(deviceContainer))
        self.calendar = CalendarCapability()
        self.push = PushNotificationService.shared
        self.legacyImporter = LegacyImporter()
        if let rawTab = deviceSettings.read(.lastSelectedTab),
           let restoredTab = CloudAppTab(rawValue: rawTab) {
            selectedTab = restoredTab
        }
    }

    func isCurrentGeneration(_ candidate: UUID?) -> Bool {
        candidate == sessionGeneration
    }

    private func isCurrentLifetime(_ lifetime: CloudAccountLifetime) -> Bool {
        scope.lifetime === lifetime && lifetime.isActive
    }

    private func activeAuthenticatedScope(for generation: UUID) throws -> CloudAccountScope {
        let current = scope
        guard isCurrentGeneration(generation),
              current.accountId != nil,
              accountDeletion != .submitting else {
            throw CancellationError()
        }
        try current.lifetime.check()
        return current
    }

    // MARK: - Boot, sync & routing

    public func bootstrap() async {
        guard let session = await auth.currentSession() else {
            stage = .unauthenticated
            return
        }
        do {
            try await establishSession(accountId: session.accountId, tokens: nil, appleSubject: nil)
        } catch {
            errorMessage = "cloud_account_cache_open_failed"
            await endSession(eraseCache: false)
        }
    }

    public func runInitialSync() async {
        let current = scope
        guard let accountId = current.accountId,
              current.lifetime.isActive,
              accountDeletion != .submitting else { return }
        let generation = sessionGeneration
        syncTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await current.sync.initialSync(accountId: accountId)
                try current.lifetime.check()
                try Task.checkCancellation()
                if enableRealtime { await current.realtime.connect() }
                try current.lifetime.check()
                try Task.checkCancellation()
                if self.isCurrentGeneration(generation), self.stage == .loading || self.stage == .offline {
                    await self.routeAfterSync()
                }
            } catch {
                guard current.lifetime.isActive, !Task.isCancelled, self.isCurrentGeneration(generation) else { return }
                self.logger.notice("initial sync failed: \(String(describing: error), privacy: .private)")
                self.errorMessage = "cloud_sync_unavailable"
                self.stage = .offline
            }
        }
        syncTask = task
        await task.value
        if syncTask == task {
            syncTask = nil
        }
    }

    func routeAfterSync() async {
        let current = scope
        guard current.isAuthenticatedActive else { return }
        do {
            stage = try await current.resolvePostSyncStage()
            errorMessage = nil
            if stage == .ready {
                await bootstrapPushIfReady()
                consumePendingPushRouteIfReady()
            }
        } catch {
            guard current.lifetime.isActive else { return }
            stage = .offline
            errorMessage = "cloud_onboarding_unavailable"
        }
    }

    func transition(to newStage: BootStage) {
        stage = newStage
        if newStage == .ready {
            Task { await bootstrapPushIfReady() }
            consumePendingPushRouteIfReady()
        }
    }

    func resume() async {
        let active = scope
        guard active.isAuthenticatedActive else { return }
        if await active.authService.checkAppleCredentialRevoked() {
            await active.authService.performSessionRevocation(.appleCredentialRevoked)
        } else if active.lifetime.isActive {
            await runInitialSync()
        }
    }

    func cachedConversationTitle(conversationId: String) -> String? {
        scope.cachedConversationTitle(conversationId: conversationId)
    }

    private func bootstrapPushIfReady() async {
        let lifetime = scope.lifetime
        let generation = sessionGeneration
        guard enablePush, scope.isAuthenticatedActive, stage == .ready, !pushBootstrapped else { return }
        await push.bootstrap(shouldRegister: { lifetime.isActive }) { [weak self] route in
            Task { @MainActor [weak self] in
                guard let self, lifetime.isActive else { return }
                self.handleIncomingPushRoute(route)
            }
        }
        guard isCurrentGeneration(generation),
              scope.lifetime === lifetime,
              lifetime.isActive,
              scope.isAuthenticatedActive,
              stage == .ready else { return }
        pushBootstrapped = true
    }

    func handleIncomingPushRoute(_ route: PushRoute) {
        guard scope.isAuthenticatedActive else { return }
        pendingPushRoute = route
        if stage == .ready {
            consumePendingPushRouteIfReady()
        }
    }

    private func consumePendingPushRouteIfReady() {
        guard stage == .ready, let route = pendingPushRoute else { return }
        pendingPushRoute = nil
        applyPushRoute(route)
    }

    private func applyPushRoute(_ route: PushRoute) {
        switch route {
        case .chat(let conversationId):
            selectedTab = .chats
            pendingDeepLink = .chat(conversationId: conversationId)
        case .proactiveMessage(let conversationId, _):
            selectedTab = .chats
            pendingDeepLink = .chat(conversationId: conversationId)
        case .friendRequest(let requestId):
            selectedTab = .contacts
            pendingDeepLink = .friendRequest(requestId: requestId)
        case .groupInvitation(let invitationId):
            selectedTab = .contacts
            pendingDeepLink = .groupInvitation(invitationId: invitationId)
        case .moment(let momentId):
            selectedTab = .moments
            pendingDeepLink = .moment(momentId: momentId)
        }
    }

    // MARK: - Realtime callbacks

    func handleRealtimeEvent(_ event: RealtimeClient.RealtimeEvent, lifetime: CloudAccountLifetime) async {
        guard isCurrentLifetime(lifetime) else { return }
        lastRealtimeEvent = event
        await runDeltaSyncAfterRealtime()
    }

    func handleRealtimeGap(lifetime: CloudAccountLifetime) async {
        guard isCurrentLifetime(lifetime) else { return }
        logger.notice("realtime gap detected; running delta sync")
        await runDeltaSyncAfterRealtime()
    }

    private func runDeltaSyncAfterRealtime() async {
        let current = scope
        guard let accountId = current.accountId, current.lifetime.isActive else { return }
        do {
            try await current.sync.runSync(accountId: accountId)
        } catch {
            logger.notice(
                "realtime delta sync failed: \(String(describing: error), privacy: .public)",
            )
        }
    }

    // MARK: - Sign-in, sign-out & account deletion

    public func devSignIn(displayName: String) async throws {
        try await performSignInExchange(
            endpoint: Endpoints.devSignIn(displayName: displayName),
            body: DevSignInBody(displayName: displayName),
            appleSubject: nil,
        )
    }

    func performSignInExchange<Body: Encodable & Sendable>(
        endpoint: APIEndpoint,
        body: Body,
        appleSubject: String?,
    ) async throws {
        let initialGeneration = sessionGeneration
        let response = try await http.send(
            endpoint,
            method: "POST",
            body: body,
            as: AuthTokenExchangeResponse.self,
        )
        try await acceptSignIn(
            AuthTokens(
                accessToken: response.accessToken,
                refreshToken: response.refreshToken,
                accountId: response.accountId,
                actorId: response.actorId,
                accessExpiresAt: response.accessExpiresAt,
            ),
            generation: initialGeneration,
            appleSubject: appleSubject,
        )
    }

    func acceptSignIn(_ tokens: AuthTokens, generation: UUID, appleSubject: String? = nil) async throws {
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        try await establishSession(accountId: tokens.accountId, tokens: tokens, appleSubject: appleSubject)
    }

    private func establishSession(accountId: String, tokens: AuthTokens?, appleSubject: String?) async throws {
        guard !changingSession, accountDeletion != .submitting, !accountId.isEmpty else {
            throw CancellationError()
        }
        let nextContainer = try makeAccountContainer(accountId)
        changingSession = true
        let next = CloudAccountScope(
            accountId: accountId,
            container: nextContainer,
            environment: environment,
            auth: auth,
            urlSession: urlSession,
        )
        let previous = scope
        previous.lifetime.end()
        stage = .loading
        clearAccountPresentation()
        errorMessage = nil
        accountDeletion = .idle
        if enablePush, previous.accountId != nil { await push.unregister() }
        await previous.stop()
        if let tokens {
            await auth.update(tokens: tokens)
            if let appleSubject {
                await auth.storeAppleSubject(appleSubject)
            } else {
                await auth.clearAppleSubject()
            }
        }
        scope = next
        await next.activateHandlers(
            onEvent: { [weak self] event, lifetime in
                await self?.handleRealtimeEvent(event, lifetime: lifetime)
            },
            onGap: { [weak self] lifetime in
                await self?.handleRealtimeGap(lifetime: lifetime)
            },
            onRevoked: { [weak self] lifetime in
                await self?.onSessionRevoked(lifetime: lifetime)
            },
        )
        changingSession = false
        await runInitialSync()
    }

    private func clearAccountPresentation() {
        syncTask?.cancel()
        syncTask = nil
        sessionGeneration = UUID()
        lastRealtimeEvent = nil
        pendingDeepLink = nil
        pendingPushRoute = nil
        router.pending = nil
        revocationPending = false
        pushBootstrapped = false
        selectedTab = .chats
    }

    @discardableResult
    public func deleteAccount() async -> Bool {
        guard scope.accountId != nil, accountDeletion != .submitting, !changingSession else {
            return false
        }
        accountDeletion = .submitting
        let current = scope
        guard await current.requestAccountDeletion() else {
            accountDeletion = .requestFailed
            logger.notice("account deletion was not acknowledged")
            if revocationPending { await endSession(eraseCache: false) }
            return false
        }
        accountDeletion = await endSession(eraseCache: true) ? .pendingServerDeletion : .localCleanupFailed
        return true
    }

    public func signOut() async {
        guard !changingSession, accountDeletion != .submitting else { return }
        await endSession(eraseCache: false)
    }

    private func onSessionRevoked(lifetime: CloudAccountLifetime) async {
        guard isCurrentLifetime(lifetime), !changingSession else { return }
        if accountDeletion == .submitting {
            revocationPending = true
            return
        }
        await endSession(eraseCache: false)
    }

    @discardableResult
    private func endSession(eraseCache: Bool) async -> Bool {
        changingSession = true
        defer { changingSession = false }
        syncTask?.cancel()
        syncTask = nil
        let previous = scope
        previous.lifetime.end()
        stage = .loading
        clearAccountPresentation()
        await previous.realtime.disconnect()
        await previous.stop()
        if enablePush { await push.unregister() }
        var cleared = await auth.clear()
        scope = CloudAccountScope(
            accountId: nil,
            container: unauthenticatedContainer,
            environment: environment,
            auth: auth,
            urlSession: urlSession,
        )
        if eraseCache {
            do {
                try previous.container.erase()
            } catch {
                cleared = false
                logger.error("account cache erase failed")
            }
        }
        stage = .unauthenticated
        if !cleared { errorMessage = "cloud_account_cleanup_failed" }
        return cleared
    }

    // MARK: - Portable archive merge readback

    func refreshAfterPortableMerge(_ receipt: PortableBackupMergeService.Receipt, generation: UUID) async throws {
        let current = try activeAuthenticatedScope(for: generation)
        try await current.conversations.retainArchiveReadback(receipt)
        try await retryPortableMergeReadback(generation: generation)
    }

    func hasPendingPortableMergeReadback(generation: UUID) async -> Bool {
        guard isCurrentGeneration(generation), scope.accountId != nil else { return false }
        let current = scope
        let pending = try? await current.conversations.pendingArchiveReadback()
        return isCurrentGeneration(generation) && current.lifetime.isActive && pending?.isEmpty == false
    }

    func retryPortableMergeReadback(generation: UUID) async throws {
        let current = try activeAuthenticatedScope(for: generation)
        guard let actorId = await auth.currentActorId() else { throw CancellationError() }
        try current.lifetime.check()
        defer {
            if isCurrentGeneration(generation), current.lifetime.isActive {
                archiveMergeRevision = UUID()
            }
        }
        try await current.conversations.reconcileRetainedArchiveReadback(myActorId: actorId)
        try current.lifetime.check()
    }
}
