import Foundation
import SwiftData
import os

// MARK: - Session Lifecycle & Transitions

extension CloudAppState {
    func establishSession(accountId: String, tokens: AuthTokens?, appleSubject: String?) async throws {
        guard !changingSession, accountDeletion != .submitting, !accountId.isEmpty else {
            throw CancellationError()
        }
        changingSession = true
        defer {
            if changingSession {
                changingSession = false
            }
        }
        let nextContainer = try makeAccountContainer(accountId)
        do {
            let next = CloudAccountScope(
                accountId: accountId,
                container: nextContainer,
                environment: environment,
                auth: auth,
                urlSession: urlSession,
            )
            let previous = scope
            stage = .loading
            clearAccountPresentation()
            errorMessage = nil
            accountDeletion = .idle
            if enablePush, previous.accountId != nil { await push.unregister() }
            await previous.stop()
            previous.lifetime.end()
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
            await runInitialSync()
        } catch {
            stage = .unauthenticated
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func clearAccountPresentation() {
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

    func onSessionRevoked(lifetime: CloudAccountLifetime) async {
        guard isCurrentLifetime(lifetime), !changingSession else { return }
        if accountDeletion == .submitting {
            revocationPending = true
            return
        }
        await endSession(eraseCache: false)
    }

    @discardableResult
    func endSession(eraseCache: Bool) async -> Bool {
        changingSession = true
        defer { changingSession = false }
        let previous = scope
        let expectedGeneration = sessionGeneration
        stage = .loading
        clearAccountPresentation()
        accountDeletion = .idle
        await previous.realtime.disconnect()
        await previous.stop()
        previous.lifetime.end()
        if enablePush { await push.unregister() }
        var cleared = await auth.clear()
        var skippedCacheEraseDueToGeneration = false
        if eraseCache {
            // Only skip cache erase if a *different* session transition replaced the
            // active generation while tearing down (clearAccountPresentation() above
            // intentionally rotates sessionGeneration once for this endSession call).
            let generationStillValid = sessionGeneration == expectedGeneration || changingSession
            if generationStillValid {
                do {
                    try previous.container.erase()
                } catch {
                    cleared = false
                    logger.error("account cache erase failed")
                }
            } else {
                skippedCacheEraseDueToGeneration = true
                logger.warning("skipped account cache erase due to stale session generation")
            }
        }
        if sessionGeneration == expectedGeneration || changingSession {
            scope = CloudAccountScope(
                accountId: nil,
                container: unauthenticatedContainer,
                environment: environment,
                auth: auth,
                urlSession: urlSession,
            )
            stage = .unauthenticated
            if skippedCacheEraseDueToGeneration {
                errorMessage = "cloud_account_cache_erase_skipped"
                logger.warning("endSession skipped cache erase due to stale session generation (cleared=\(cleared))")
            } else if !cleared {
                errorMessage = "cloud_account_cleanup_failed"
                logger.warning("endSession completed with incomplete cleanup (eraseCache=\(eraseCache))")
            }
        } else {
            logger.notice("skipped stale endSession scope/stage reset after session transition")
        }
        return cleared && !skippedCacheEraseDueToGeneration
    }
}
