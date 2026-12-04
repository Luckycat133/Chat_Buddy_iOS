import Foundation
import SwiftData

/// `@MainActor` local SwiftData projections and read-cursor helpers for
/// conversations, messages, group invitations, and actor display dictionaries.
@MainActor
struct ConversationCacheQueries {
    private struct ConversationActivity {
        var latest: CachedMessage?
        var unreadCount = 0

        mutating func include(_ message: CachedMessage, readThrough: Int) {
            if message.sequence > readThrough { unreadCount += 1 }
            if let latest, latest.sequence > message.sequence { return }
            latest = message
        }
    }

    let context: ModelContext

    func conversationList(myActorId: String?) -> [ConversationRepository.ConversationListItem] {
        guard let tombstoneSet = try? SyncTombstoneBook.deletedConversationIDs(in: context) else {
            return []
        }
        let conversations = (try? context.fetch(
            FetchDescriptor<CachedConversation>(
                sortBy: [SortDescriptor(\.createdAt, order: .reverse)],
            ),
        )) ?? []
        let messages = (try? context.fetch(FetchDescriptor<CachedMessage>())) ?? []
        let members = (try? context.fetch(FetchDescriptor<CachedConversationMember>())) ?? []
        let actorNames = Self.actorNamesById(in: context)

        let myMemberships = Dictionary(
            members.lazy.filter { $0.actorId == myActorId }.map { ($0.conversationId, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        var activity: [String: ConversationActivity] = [:]
        for message in messages where message.deletedAt == nil {
            let readThrough = myMemberships[message.conversationId]?.lastReadSequence ?? 0
            activity[message.conversationId, default: .init()].include(message, readThrough: readThrough)
        }

        var items: [ConversationRepository.ConversationListItem] = []
        for conversation in conversations where !tombstoneSet.contains(conversation.id) {
            let summary = activity[conversation.id]
            let last = summary?.latest
            let myMember = myMemberships[conversation.id]
            let kind = RemoteConversationType(serverValue: conversation.type)
            // A rebuilt, server-listed private direct may legitimately be empty;
            // never surface unowned empty chats.
            guard last != nil || (kind.isDirect && myMember?.status == "active") else { continue }
            let title: String?
            switch kind {
            case .group:
                title = conversation.publicName
            case .hiddenAiDirect:
                continue
            case .direct, .unknown:
                title = last.flatMap { actorNames[$0.senderActorId] } ?? conversation.publicName
            }
            items.append(
                ConversationRepository.ConversationListItem(
                    id: conversation.id,
                    type: conversation.type,
                    publicName: title,
                    unreadCount: summary?.unreadCount ?? 0,
                    lastMessagePreview: last?.content,
                    lastActivityAt: last?.createdAt ?? conversation.createdAt,
                ),
            )
        }
        return items
    }

    func messages(conversationId: String) -> [RemoteMessageDTO] {
        do {
            guard try SyncTombstoneBook.conversationDeletedAt(conversationId, in: context) == nil else {
                return []
            }
        } catch {
            return []
        }
        let rows = (try? context.fetch(
            FetchDescriptor<CachedMessage>(
                predicate: #Predicate { $0.conversationId == conversationId },
                sortBy: [SortDescriptor(\.sequence)],
            ),
        )) ?? []
        return rows.lazy.filter { $0.deletedAt == nil }.map { $0.asRemoteDTO() }
    }

    func markReadLocally(conversationId: String, myActorId: String) {
        CachedEntityStore.advanceReadCursorToLatestMessage(
            conversationId: conversationId,
            actorId: myActorId,
            in: context,
        )
    }

    func invitations(conversationId: String) -> [ConversationRepository.InvitationRow] {
        let invitations = (try? context.fetch(
            FetchDescriptor<CachedGroupInvitation>(
                predicate: #Predicate { $0.conversationId == conversationId },
            ),
        )) ?? []
        let names = Self.actorNamesById(in: context)
        return invitations.map {
            ConversationRepository.InvitationRow(
                id: $0.id,
                conversationId: $0.conversationId,
                inviteeActorId: $0.inviteeActorId,
                inviteeName: names[$0.inviteeActorId] ?? $0.inviteeActorId,
                status: $0.status,
            )
        }
    }

    func conversationSnapshot(id: String) -> CachedConversationSnapshot? {
        guard let row = try? CachedEntityStore.fetchConversation(id: id, in: context) else {
            return nil
        }
        let members = (try? context.fetch(
            FetchDescriptor<CachedConversationMember>(
                predicate: #Predicate { $0.conversationId == id },
            ),
        )) ?? []
        return CachedConversationSnapshot(
            id: row.id,
            type: row.type,
            publicName: row.publicName,
            status: row.status,
            memberCount: members.filter { $0.status == "active" }.count,
            deletedAt: nil,
        )
    }

    // MARK: - Shared actor & membership indexes

    static func actorNamesById(in context: ModelContext) -> [String: String] {
        let actors = (try? context.fetch(FetchDescriptor<CachedActor>())) ?? []
        return Dictionary(
            actors.map { ($0.id, $0.publicName) },
            uniquingKeysWith: { _, latest in latest },
        )
    }

    static func actorBriefsById(in context: ModelContext) -> [String: ActorBrief] {
        let actors = (try? context.fetch(FetchDescriptor<CachedActor>())) ?? []
        return Dictionary(
            actors.map {
                (
                    $0.id,
                    ActorBrief(
                        publicName: $0.publicName,
                        isCharacter: RemoteActorType(serverValue: $0.type).isCharacter,
                    ),
                )
            },
            uniquingKeysWith: { _, latest in latest },
        )
    }

    static func activeMemberCounts(in context: ModelContext) -> [String: Int] {
        let members = (try? context.fetch(FetchDescriptor<CachedConversationMember>())) ?? []
        return Dictionary(
            grouping: members.filter { $0.status == "active" },
            by: \.conversationId,
        ).mapValues(\.count)
    }
}
