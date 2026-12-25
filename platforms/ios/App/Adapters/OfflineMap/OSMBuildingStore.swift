import Foundation

/// Real OSM building footprints around the rider.
///
/// The bundled `shaanxi-v1.sqlite` pack only carries the road network
/// (`metadata.building_count = 0`), so every MapScene used to reach the round
/// display with `buildings = []`. OpenFreeMap publishes the OpenStreetMap
/// `building` layer up to z14; this store downloads just that layer for the
/// few tiles around the rider, keeps it on disk, and hands the candidates to
/// `SurroundingMapStore` so the 3D face extrudes real footprints.
actor OSMBuildingStore {
    private let root: URL
    private let maximumCachedTiles = 24
    private let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    private var memory: [BuildingTileID: [OfflineMapBuilding]] = [:]
    private var memoryOrder: [BuildingTileID] = []
    private var inFlight: [BuildingTileID: Task<[OfflineMapBuilding], Error>] = [:]
    private var cachedTemplate: String?
    private var retryAfter = Date.distantPast

    init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// Buildings whose footprint can appear inside the rider's window. Tiles
    /// cached on a previous ride are reused without touching the network.
    func buildings(around origin: OfflineMapPointE6, radiusM: Double) async -> [OfflineMapBuilding] {
        let tiles = OpenStreetMapTileDownloader.buildingTileIDs(
            latitudeDeg: Double(origin.latitudeE6) / 1_000_000,
            longitudeDeg: Double(origin.longitudeE6) / 1_000_000,
            radiusM: radiusM
        )
        guard !tiles.isEmpty else { return [] }
        var collected: [OfflineMapBuilding] = []
        for tile in tiles {
            if let values = await load(tile) {
                collected.append(contentsOf: values)
            }
        }
        return Self.within(collected, origin: origin, radiusM: radiusM)
    }

    private func load(_ tile: BuildingTileID) async -> [OfflineMapBuilding]? {
        if let values = memory[tile] { return values }
        if let values = readDisk(tile) {
            remember(tile, values)
            return values
        }
        guard Date() >= retryAfter else { return nil }
        do {
            let template = try await tileTemplate()
            let values = try await fetch(tile, template: template)
            remember(tile, values)
            writeDisk(tile, values)
            return values
        } catch {
            // A dead network must not retry on every navigation update.
            retryAfter = Date().addingTimeInterval(90)
            return nil
        }
    }

    private func tileTemplate() async throws -> String {
        if let cachedTemplate { return cachedTemplate }
        let value = try await OpenStreetMapTileDownloader.tileTemplate()
        cachedTemplate = value
        return value
    }

    private func fetch(
        _ tile: BuildingTileID,
        template: String
    ) async throws -> [OfflineMapBuilding] {
        if let existing = inFlight[tile] { return try await existing.value }
        let task = Task {
            try await OpenStreetMapTileDownloader.buildings(for: tile, template: template)
        }
        inFlight[tile] = task
        defer { inFlight[tile] = nil }
        return try await task.value
    }

    private func remember(_ tile: BuildingTileID, _ values: [OfflineMapBuilding]) {
        memory[tile] = values
        memoryOrder.removeAll { $0 == tile }
        memoryOrder.append(tile)
        while memoryOrder.count > maximumCachedTiles {
            memory.removeValue(forKey: memoryOrder.removeFirst())
        }
    }

    private func readDisk(_ tile: BuildingTileID) -> [OfflineMapBuilding]? {
        let url = root.appendingPathComponent(tile.filename)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) <= maximumAge,
              let data = try? Data(contentsOf: url),
              data.count <= 8 * 1_024 * 1_024,
              let values = try? JSONDecoder().decode([OfflineMapBuilding].self, from: data)
        else { return nil }
        return values
    }

    private func writeDisk(_ tile: BuildingTileID, _ values: [OfflineMapBuilding]) {
        guard let data = try? JSONEncoder().encode(values),
              data.count <= 8 * 1_024 * 1_024 else { return }
        try? data.write(to: root.appendingPathComponent(tile.filename), options: .atomic)
    }

    /// Cheap bounding-box filter: the scene query still performs the exact
    /// circular clip, but this keeps thousands of distant footprints out of
    /// the per-update dedupe and ranking work.
    private static func within(
        _ buildings: [OfflineMapBuilding],
        origin: OfflineMapPointE6,
        radiusM: Double
    ) -> [OfflineMapBuilding] {
        let latitudeDelta = radiusM / 111_195
        let longitudeDelta = latitudeDelta /
            max(0.01, cos(Double(origin.latitudeE6) / 1_000_000 * .pi / 180))
        let latitudeSpan = Int64((latitudeDelta * 1_000_000).rounded(.up))
        let longitudeSpan = Int64((longitudeDelta * 1_000_000).rounded(.up))
        let minimumLatitude = Int64(origin.latitudeE6) - latitudeSpan
        let maximumLatitude = Int64(origin.latitudeE6) + latitudeSpan
        let minimumLongitude = Int64(origin.longitudeE6) - longitudeSpan
        let maximumLongitude = Int64(origin.longitudeE6) + longitudeSpan
        return buildings.filter { building in
            guard let first = building.points.first else { return false }
            var lowestLatitude = Int64(first.latitudeE6)
            var highestLatitude = lowestLatitude
            var lowestLongitude = Int64(first.longitudeE6)
            var highestLongitude = lowestLongitude
            for point in building.points.dropFirst() {
                lowestLatitude = min(lowestLatitude, Int64(point.latitudeE6))
                highestLatitude = max(highestLatitude, Int64(point.latitudeE6))
                lowestLongitude = min(lowestLongitude, Int64(point.longitudeE6))
                highestLongitude = max(highestLongitude, Int64(point.longitudeE6))
            }
            return highestLatitude >= minimumLatitude && lowestLatitude <= maximumLatitude &&
                highestLongitude >= minimumLongitude && lowestLongitude <= maximumLongitude
        }
    }
}
