import Foundation

/// Lightweight persistent entry representing an installed application in the catalog.
public struct CachedAppEntry: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var path: String
    public var bundleIdentifier: String

    public init(
        id: String,
        name: String,
        path: String,
        bundleIdentifier: String
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.bundleIdentifier = bundleIdentifier
    }
}

/// Stores and restores the cached application catalog to enable instantaneous
/// cold start with a complete layout snapshot before the background disk rescan finishes.
public enum AppCatalogCacheStore {
    public static var cacheFileURL: URL {
        LaunchpadPreferenceStore.layoutSupportDirectory
            .appendingPathComponent("catalog-cache.json")
    }

    public static func loadEntries() -> [CachedAppEntry] {
        let url = cacheFileURL
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([CachedAppEntry].self, from: data) else {
            return []
        }
        return entries
    }

    @discardableResult
    public static func saveEntries(_ entries: [CachedAppEntry]) -> Bool {
        let url = cacheFileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            let data = try encoder.encode(entries)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
