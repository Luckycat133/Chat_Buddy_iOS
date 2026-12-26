import Foundation

/// Facade that wires together `DataExporter` and `DataImporter` with the
/// managers and stores they require.
///
/// Created once at the app root with all dependencies, then injected into the
/// environment so `ExportImportView` (and any other backup UI) only needs to
/// read a single `@Environment(DataBackupCoordinator.self)` instead of 15
/// separate environment objects.
@Observable final class DataBackupCoordinator {
    private let configStore: APIConfigStore
    private let localization: LocalizationManager
    private let themeManager: ThemeManager
    private let accentColorManager: AccentColorManager
    private let appState: AppState
    private let stores: [any StoreReloading]
    /// Non-isolated teardown on purpose — see `LegacyImporter.nonisolated deinit`.
    /// Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` this type gets an isolated
    /// deinit, so releasing it off the main actor frees the instance twice.
    nonisolated deinit {}

    init(
        configStore: APIConfigStore,
        localization: LocalizationManager,
        themeManager: ThemeManager,
        accentColorManager: AccentColorManager,
        appState: AppState,
        stores: [any StoreReloading]
    ) {
        self.configStore = configStore
        self.localization = localization
        self.themeManager = themeManager
        self.accentColorManager = accentColorManager
        self.appState = appState
        self.stores = stores
    }

    /// Encodes the full app backup (storage, moments images, API config, settings).
    func exportData(includeSensitiveData: Bool) throws -> Data {
        try DataExporter.exportToData(
            configStore: configStore,
            includeSensitiveData: includeSensitiveData
        )
    }

    /// Async export path that drains in-flight `StorageService` writes before encoding.
    func exportDataAsync(includeSensitiveData: Bool) async throws -> Data {
        try await DataExporter.exportToDataAsync(
            configStore: configStore,
            includeSensitiveData: includeSensitiveData
        )
    }

    private static let preferencesEncoder = JSONEncoder()

    func exportPortablePreferences() throws -> Data {
        try Self.preferencesEncoder.encode(PortablePreferences(localization: localization, theme: themeManager))
    }

    /// Imports a backup blob, applying it to all wired managers and reloading stores.
    /// Returns the number of items restored.
    @discardableResult
    func importBackup(from data: Data) throws -> Int {
        if let portable = try PortablePreferences.decodeIfPresent(data) {
            portable.apply(localization: localization, theme: themeManager)
            return 5
        }
        return try DataImporter.importBackup(
            from: data,
            configStore: configStore,
            localization: localization,
            themeManager: themeManager,
            accentColorManager: accentColorManager,
            appState: appState,
            stores: stores
        )
    }
}
