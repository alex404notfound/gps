import Foundation
import Testing
@testable import GPSCore

@Suite struct RecentPlacesTests {
    private func place(_ name: String, _ lat: Double) -> SavedPlace {
        SavedPlace(name: name, coordinate: Coordinate(latitude: lat, longitude: 1))
    }

    @Test func sameFirstPlaceSkipsWrite() {
        let current = [place("A", 1), place("B", 2)]
        #expect(RecentPlaces.recording(name: "A", coordinate: current[0].coordinate, in: current) == nil)
    }

    @Test func sameCoordinateNewNameUpdates() {
        let current = [place("A", 1)]
        let updated = RecentPlaces.recording(name: "Renamed", coordinate: current[0].coordinate, in: current)
        #expect(updated?.count == 1)
        #expect(updated?.first?.name == "Renamed")
    }

    @Test func existingCoordinateMovesToFrontWithoutDuplicate() {
        let current = [place("A", 1), place("B", 2)]
        let updated = RecentPlaces.recording(name: "B", coordinate: current[1].coordinate, in: current)
        #expect(updated?.map(\.name) == ["B", "A"])
    }

    @Test func capsAtTwelve() {
        let current = (0..<12).map { place("P\($0)", Double($0)) }
        let updated = RecentPlaces.recording(name: "New", coordinate: Coordinate(latitude: 50, longitude: 1), in: current)
        #expect(updated?.count == 12)
        #expect(updated?.first?.name == "New")
        #expect(updated?.last?.name == "P10")
    }
}
