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

    func load() throws -> PlaceCollection {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return PlaceCollection()
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data()
        guard data.count <= Self.maximumFileSize else { throw GPSError.storage("Saved places exceed the supported size. The existing file was preserved.") }
        var collection = try JSONDecoder().decode(PlaceCollection.self, from: data)
        collection.favorites = collection.favorites.filter { $0.coordinate.isValid }
        collection.recent = Array(collection.recent.lazy.filter { $0.coordinate.isValid }.prefix(12))
        return collection
    }

    func save(_ collection: PlaceCollection) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(collection)
        guard data.count <= Self.maximumFileSize else {
            throw GPSError.storage("Saved places exceed the supported size. Remove some places before saving.")
        }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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
    func save(_ collection: PlaceCollection) throws { try store.save(collection) }
    func moveExistingFileAside() throws -> URL? { try store.moveExistingFileAside() }
}
