import Foundation

struct PlaceCollection: Codable, Sendable {
    var favorites: [SavedPlace] = []
    var recent: [SavedPlace] = []
}

struct PlaceStore: Sendable {
    static let maximumFileSize = 1_048_576
    private let fileURL: URL?

    init(fileURL: URL? = nil) { self.fileURL = fileURL }

    private var url: URL {
        if let fileURL { return fileURL }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GPS", isDirectory: true)
            .appendingPathComponent("places.json")
    }

    private var recentURL: URL { url.deletingLastPathComponent().appendingPathComponent("recent.json") }

    private static func validRecents(_ places: [SavedPlace]) -> [SavedPlace] {
        Array(places.lazy.filter { $0.coordinate.isValid }.prefix(RecentPlaces.limit))
    }

    /// Reads at most the size cap; returns nil when the file does not exist.
    private func readCapped(_ fileURL: URL) throws -> Data? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
        defer { try? handle.close() }
        return try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data()
    }

    func load() throws -> PlaceCollection {
        guard let data = try readCapped(url) else {
            // No favorites file: recents may still exist on their own.
            return PlaceCollection(favorites: [], recent: loadRecentFile() ?? [])
        }
        guard data.count <= Self.maximumFileSize else { throw GPSError.storage("Saved places exceed the supported size. The existing file was preserved.") }
        var collection = try JSONDecoder().decode(PlaceCollection.self, from: data)
        collection.favorites = collection.favorites.filter { $0.coordinate.isValid }
        if let recent = loadRecentFile() {
            collection.recent = recent
        } else {
            // recent.json absent or unreadable: fall back to legacy recents embedded in places.json
            // and persist them right away so a later favorites-only save cannot lose them.
            collection.recent = Self.validRecents(collection.recent)
            if !collection.recent.isEmpty, !FileManager.default.fileExists(atPath: recentURL.path) {
                try? saveRecent(collection.recent)
            }
        }
        return collection
    }

    /// nil when recent.json is absent, oversized, or corrupt. Never throws: recents are
    /// disposable and must not trigger favorites recovery.
    private func loadRecentFile() -> [SavedPlace]? {
        guard FileManager.default.fileExists(atPath: recentURL.path) else { return nil }
        guard let data = try? readCapped(recentURL), data.count <= Self.maximumFileSize,
              let places = try? JSONDecoder().decode([SavedPlace].self, from: data) else { return [] }
        return Self.validRecents(places)
    }

    private func write(_ data: Data, to destination: URL, tooLarge: String) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard data.count <= Self.maximumFileSize else { throw GPSError.storage(tooLarge) }
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Writes only places.json. The legacy `recent` key is kept as an empty array so older
    /// builds can still decode the file; current builds ignore it when recent.json exists.
    func saveFavorites(_ favorites: [SavedPlace]) throws {
        let data = try JSONEncoder().encode(PlaceCollection(favorites: favorites, recent: []))
        try write(data, to: url, tooLarge: "Saved places exceed the supported size. Remove some places before saving.")
    }

    /// Writes only recent.json (a bare JSON array of at most 12 places).
    func saveRecent(_ recent: [SavedPlace]) throws {
        let data = try JSONEncoder().encode(Array(recent.prefix(RecentPlaces.limit)))
        try write(data, to: recentURL, tooLarge: "Recent places exceed the supported size.")
    }

    func moveExistingFileAside() throws -> URL? {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let suffix = String(UUID().uuidString.prefix(8))
        let backup = url.deletingLastPathComponent().appendingPathComponent("places-recovery-\(stamp)-\(suffix).json")
        do {
            try FileManager.default.moveItem(at: url, to: backup)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
        return backup
    }
}

actor PlaceWriter {
    private let store: PlaceStore

    init(store: PlaceStore) { self.store = store }

    func load() throws -> PlaceCollection { try store.load() }
    func saveFavorites(_ favorites: [SavedPlace]) throws { try store.saveFavorites(favorites) }
    func saveRecent(_ recent: [SavedPlace]) throws { try store.saveRecent(recent) }
    func moveExistingFileAside() throws -> URL? { try store.moveExistingFileAside() }
}
