import XCTest
@testable import Chat_Buddy_iOS

final class StickerAndGreetingMigrationTests: XCTestCase {

    private func makeIsolatedStorage(name: String) -> (UserDefaults, StorageService) {
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, StorageService(defaults: defaults))
    }

    func testStickerServiceMigratesLegacyKeyAndPersistsMutationsToInjectedStore() {
        let suiteName = "StickerMigration.\(#function)"
        let (defaults, storage) = makeIsolatedStorage(name: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        struct StickerPayload: Codable {
            let favorites: [String]
            let recents: [String]
        }

        let legacyPayload = try! JSONEncoder().encode(
            StickerPayload(favorites: ["🎤"], recents: ["💙"])
        )
        defaults.set(legacyPayload, forKey: "chat-buddy:chat-buddy-stickers")

        let service = StickerService(storage: storage)
        XCTAssertEqual(service.favorites, ["🎤"])
        XCTAssertEqual(service.recents, ["💙"])
        XCTAssertNil(defaults.data(forKey: "chat-buddy:chat-buddy-stickers"))
        XCTAssertNotNil(defaults.data(forKey: "chat-buddy:stickers"))

        service.addRecent("⭐")
        XCTAssertEqual(service.recents.first, "⭐")

        let reloaded = StickerService(storage: storage)
        XCTAssertEqual(reloaded.recents.first, "⭐")
    }

    func testGreetingServiceMigrationIsScopedPerStorageInstance() {
        let suiteA = "GreetingMigrationA.\(#function)"
        let suiteB = "GreetingMigrationB.\(#function)"
        let (defaultsA, storageA) = makeIsolatedStorage(name: suiteA)
        let (defaultsB, storageB) = makeIsolatedStorage(name: suiteB)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        struct CooldownPayload: Codable {
            var perPersona: [String: Date]
            var globalLast: Date
        }

        let now = Date()
        let payloadA = try! JSONEncoder().encode(
            CooldownPayload(perPersona: ["ai-miku": now], globalLast: now)
        )
        let payloadB = try! JSONEncoder().encode(
            CooldownPayload(perPersona: ["ai-rem": now], globalLast: now)
        )

        defaultsA.set(payloadA, forKey: "chat-buddy:chat-buddy-greeting-cooldowns")
        defaultsB.set(payloadB, forKey: "chat-buddy:chat-buddy-greeting-cooldowns")

        XCTAssertTrue(storageA.migrate(legacyFullKey: "chat-buddy:chat-buddy-greeting-cooldowns", to: "greetingCooldowns"))
        XCTAssertTrue(storageB.migrate(legacyFullKey: "chat-buddy:chat-buddy-greeting-cooldowns", to: "greetingCooldowns"))

        XCTAssertNil(defaultsA.data(forKey: "chat-buddy:chat-buddy-greeting-cooldowns"))
        XCTAssertNil(defaultsB.data(forKey: "chat-buddy:chat-buddy-greeting-cooldowns"))
        XCTAssertNotNil(defaultsA.data(forKey: "chat-buddy:greetingCooldowns"))
        XCTAssertNotNil(defaultsB.data(forKey: "chat-buddy:greetingCooldowns"))
    }
}
