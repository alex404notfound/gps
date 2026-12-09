import Foundation

public enum RecentPlaces {
    public static let limit = 12

    /// Returns the recents list after recording a Set at `coordinate`, or nil when the list
    /// would not meaningfully change (the newest entry already has the same coordinate and name),
    /// so the caller can skip the disk write.
    public static func recording(name: String, coordinate: Coordinate, in current: [SavedPlace]) -> [SavedPlace]? {
        if let first = current.first, first.coordinate == coordinate, first.name == name { return nil }
        var updated = current
        updated.removeAll { $0.coordinate == coordinate }
        updated.insert(SavedPlace(name: name, coordinate: coordinate), at: 0)
        return Array(updated.prefix(limit))
    }
}
