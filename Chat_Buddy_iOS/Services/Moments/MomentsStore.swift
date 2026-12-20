import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import os.log

/// Observable store for the Moments social feed.
/// Persists a single `MomentsData` blob at `chat-buddy:moments`.
@MainActor @Observable final class MomentsStore: StoreReloading {
    private(set) var posts: [MomentPost] = []
    var lastAIPostTime: [String: Double] = [:]
    var draftText: String = ""
    var draftLocation: String? = nil
    var lastStoryEventDate: String? = nil

    private static let storageKey = "moments"
    private static let logger = Logger.app(category: "MomentsStore")
    private static let momentsFolderName = "moments"
    /// Non-isolated teardown on purpose — see `LegacyImporter.nonisolated deinit`.
    /// Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` this type gets an isolated
    /// deinit, so releasing it off the main actor frees the instance twice.
    nonisolated deinit {}

    // MARK: - Init

    init() {
        reloadFromStorage()
    }

    /// Reload all in-memory moments state from persisted storage.
    func reloadFromStorage() {
        let data: MomentsData = StorageService.shared.get(Self.storageKey, default: .empty)
        posts = data.posts
        lastAIPostTime = data.lastAIPostTime
        draftText = data.draftText ?? ""
        draftLocation = data.draftLocation
        lastStoryEventDate = data.lastStoryEventDate
    }

    // MARK: - CRUD

    /// Creates a new post. Saves image data to disk and returns the new post ID.
    @discardableResult
    func createPost(
        content: String,
        imageData: [Data],
        location: String?,
        authorId: String = "user-me"
    ) -> String {
        let paths = imageData.compactMap { Self.saveImage($0) }
        let post = MomentPost(authorId: authorId, content: content, imagePaths: paths, location: location)
        posts.insert(post, at: 0)
        save()
        return post.id
    }

    func deletePost(id: String) {
        if let idx = posts.firstIndex(where: { $0.id == id }) {
            let post = posts[idx]
            post.imagePaths.forEach { Self.deleteImage($0) }
            posts.remove(at: idx)
            save()
        }
    }

    /// Toggles like state and returns whether the user is liked after the operation.
    @discardableResult
    func toggleLike(postId: String, userId: String = "user-me") -> Bool {
        guard let idx = posts.firstIndex(where: { $0.id == postId }) else { return false }
        if let likeIdx = posts[idx].likes.firstIndex(of: userId) {
            posts[idx].likes.remove(at: likeIdx)
            save()
            return false
        } else {
            posts[idx].likes.append(userId)
            save()
            return true
        }
    }

    func addReaction(postId: String, emoji: String, userId: String = "user-me") {
        guard let idx = posts.firstIndex(where: { $0.id == postId }) else { return }
        var emojiUsers = posts[idx].reactions[emoji] ?? []
        if let uIdx = emojiUsers.firstIndex(of: userId) {
            emojiUsers.remove(at: uIdx)
        } else {
            emojiUsers.append(userId)
        }
        if emojiUsers.isEmpty {
            posts[idx].reactions.removeValue(forKey: emoji)
        } else {
            posts[idx].reactions[emoji] = emojiUsers
        }
        save()
    }

    @discardableResult
    func addComment(
        postId: String,
        content: String,
        authorId: String,
        replyTo: MomentComment.ReplyReference? = nil
    ) -> String {
        guard let idx = posts.firstIndex(where: { $0.id == postId }) else { return "" }
        let comment = MomentComment(authorId: authorId, content: content, replyTo: replyTo)
        posts[idx].comments.append(comment)
        save()
        return comment.id
    }

    func deleteComment(postId: String, commentId: String) {
        guard let pIdx = posts.firstIndex(where: { $0.id == postId }) else { return }
        posts[pIdx].comments.removeAll { $0.id == commentId }
        save()
    }

    func saveDraft(text: String, location: String?) {
        draftText = text
        draftLocation = location
        save()
    }

    func clearDraft() {
        draftText = ""
        draftLocation = nil
        save()
    }

    func recordAIPost(personaId: String) {
        lastAIPostTime[personaId] = Date().timeIntervalSince1970
        save()
    }

    func recordStoryEvent(date: String) {
        lastStoryEventDate = date
        save()
    }

    /// Adds a post with a custom createdAt (e.g. for seeding historical posts).
    /// Inserts and keeps array sorted newest-first.
    func addHistoricalPost(_ post: MomentPost) {
        posts.append(post)
        posts.sort { $0.createdAt > $1.createdAt }
        save()
    }

    // MARK: - Image Helpers

    static func momentsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent(momentsFolderName)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func imageURL(for filename: String) -> URL {
        Self.safeImageURL(for: filename) ?? Self.momentsDirectory().appendingPathComponent(URL(fileURLWithPath: filename).lastPathComponent)
    }

    private static func safeImageURL(for filename: String) -> URL? {
        let baseDir = momentsDirectory().resolvingSymlinksInPath().standardizedFileURL
        let candidate = baseDir.appendingPathComponent(URL(fileURLWithPath: filename).lastPathComponent).standardizedFileURL
        let basePath = baseDir.path.hasSuffix("/") ? baseDir.path : baseDir.path + "/"
        guard candidate.path.hasPrefix(basePath), candidate.path != baseDir.path else {
            return nil
        }
        if let values = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]),
           values.isSymbolicLink == true {
            return nil
        }
        return candidate
    }

    /// Compresses `data` to max 600px JPEG and saves to disk. Returns the filename.
    static func saveImage(_ data: Data) -> String? {
#if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        let resized = resizeImage(image, maxDimension: 600)
        guard let jpeg = resized.jpegData(compressionQuality: 0.7) else { return nil }
        let filename = "\(UUID().uuidString).jpg"
        let url = momentsDirectory().appendingPathComponent(filename)
        do {
            try jpeg.write(to: url)
            return filename
        } catch {
            Self.logger.error("Failed to save image: \(error.localizedDescription, privacy: .public)")
            return nil
        }
#else
        // Fallback for environments where UIKit is unavailable.
        let filename = "\(UUID().uuidString).img"
        let url = momentsDirectory().appendingPathComponent(filename)
        do {
            try data.write(to: url)
            return filename
        } catch {
            Self.logger.error("Failed to save image: \(error.localizedDescription, privacy: .public)")
            return nil
        }
#endif
    }

    static func deleteImage(_ filename: String) {
        guard let url = safeImageURL(for: filename) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Persistence

    private func save() {
        let data = MomentsData(
            posts: posts,
            lastAIPostTime: lastAIPostTime,
            draftText: draftText.isEmpty ? nil : draftText,
            draftLocation: draftLocation,
            lastStoryEventDate: lastStoryEventDate
        )
        StorageService.shared.set(Self.storageKey, value: data)
    }

    // MARK: - Private

#if canImport(UIKit)
    private static func resizeImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
#endif
}
