import Foundation
import MotoNavigationCore

/// z14 building tile. Kept separate from `MapTileID` because the road cache is
/// addressed at z15 while the provider only publishes buildings up to z14.
struct BuildingTileID: Codable, Hashable, Sendable {
    let x: Int
    let y: Int

    var filename: String { "14-\(x)-\(y).json" }
}

/// Downloads road geometry from the free OpenFreeMap/OpenMapTiles vector tile
/// service (OpenStreetMap data, no key required) and converts each z15 tile
/// into the app's offline `MapTileDocument` format.
enum OpenStreetMapTileDownloader {
    private static let tileJSONURL = URL(string: "https://tiles.openfreemap.org/planet")!
    private static let userAgent = "roundDisplay/0.4.1 (offline map)"
    /// Non-road classes such as footways and rail are skipped so the round
    /// display stays focused on roads a vehicle can use.
    private static let allowedClasses: Set<String> = [
        "motorway", "trunk", "primary", "secondary", "tertiary", "minor",
        "service", "living_street", "unclassified", "residential", "road",
    ]

    static func tileTemplate() async throws -> String {
        var request = URLRequest(url: tileJSONURL)
        request.timeoutInterval = 20
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let template = (object["tiles"] as? [String])?.first,
              template.contains("{z}"), template.contains("{x}"), template.contains("{y}")
        else { throw OSMVectorTileError.unavailable }
        return template
    }

    static func document(for tile: MapTileID, template: String) async throws -> MapTileDocument? {
        guard tile.isValid else { throw OSMVectorTileError.invalidTile }
        let urlString = template
            .replacingOccurrences(of: "{z}", with: "\(tile.z)")
            .replacingOccurrences(of: "{x}", with: "\(tile.x)")
            .replacingOccurrences(of: "{y}", with: "\(tile.y)")
        guard let url = URL(string: urlString) else { throw OSMVectorTileError.invalidTile }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.mapbox-vector-tile", forHTTPHeaderField: "Accept")
        var lastError: Error = OSMVectorTileError.unavailable
        for attempt in 0 ..< 3 {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw OSMVectorTileError.unavailable
                }
                if http.statusCode == 404 { return nil }
                guard (200 ..< 300).contains(http.statusCode) else {
                    throw OSMVectorTileError.httpStatus(http.statusCode)
                }
                // An empty body means the provider has no data for this tile.
                guard !data.isEmpty else { return nil }
                return try makeDocument(from: [UInt8](data), tile: tile)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(300_000_000 * (attempt + 1)))
                }
            }
        }
        throw lastError
    }

    // MARK: - Real building footprints

    /// OpenFreeMap publishes its `building` layer up to z14 (see the tileset
    /// `vector_layers` maxzoom). Route tiles stay at z15, so building lookups
    /// keep their own zoom and never share the road cache.
    static let buildingZoom = 14

    /// z14 tiles covering the requested circle, converted from GCJ-02 so the
    /// footprints line up with the ride position used for the scene origin.
    static func buildingTileIDs(
        latitudeDeg: Double,
        longitudeDeg: Double,
        radiusM: Double
    ) -> [BuildingTileID] {
        guard latitudeDeg.isFinite, longitudeDeg.isFinite,
              radiusM.isFinite, radiusM > 0,
              abs(latitudeDeg) <= 85, abs(longitudeDeg) <= 180
        else { return [] }
        let point = ChinaCoordinateTransform.gcj02ToWGS84(
            GCJ02Point(longitudeDeg: longitudeDeg, latitudeDeg: latitudeDeg)
        )
        let count = 1 << buildingZoom
        let latitudeDelta = radiusM / 111_195
        let longitudeDelta = latitudeDelta / max(0.01, cos(point.latitudeDeg * .pi / 180))
        func column(_ longitude: Double) -> Int {
            let value = (longitude + 180) / 360 * Double(count)
            return min(count - 1, max(0, Int(value.rounded(.down))))
        }
        func row(_ latitude: Double) -> Int {
            let clipped = min(85.05112878, max(-85.05112878, latitude))
            let value = (1 - asinh(tan(clipped * .pi / 180)) / .pi) / 2 * Double(count)
            return min(count - 1, max(0, Int(value.rounded(.down))))
        }
        let top = row(point.latitudeDeg + latitudeDelta)
        let bottom = row(point.latitudeDeg - latitudeDelta)
        let left = column(point.longitudeDeg - longitudeDelta)
        let right = column(point.longitudeDeg + longitudeDelta)
        guard top <= bottom, left <= right,
              (bottom - top + 1) * (right - left + 1) <= 9 else { return [] }
        return (top ... bottom).flatMap { y in
            (left ... right).map { BuildingTileID(x: $0, y: y) }
        }
    }

    /// Downloads one z14 tile and keeps only the OSM `building` layer.
    static func buildings(for tile: BuildingTileID, template: String) async throws -> [OfflineMapBuilding] {
        let urlString = template
            .replacingOccurrences(of: "{z}", with: "\(buildingZoom)")
            .replacingOccurrences(of: "{x}", with: "\(tile.x)")
            .replacingOccurrences(of: "{y}", with: "\(tile.y)")
        guard let url = URL(string: urlString) else { throw OSMVectorTileError.invalidTile }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.mapbox-vector-tile", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OSMVectorTileError.unavailable }
        if http.statusCode == 404 { return [] }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw OSMVectorTileError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty else { return [] }
        return try makeBuildings(from: [UInt8](data), tile: tile)
    }

    private static func makeBuildings(
        from data: [UInt8],
        tile: BuildingTileID
    ) throws -> [OfflineMapBuilding] {
        guard let layer = try MVTParser.parse(data).first(where: { $0.name == "building" }) else {
            return []
        }
        // One tile unit at z14 is roughly 0.5 m, so 25 m² is about 100 units².
        // Sheds and garages below that never become visible on a 466px screen.
        let latitude = tileLatitude(tile)
        let metresPerUnit = 40_075_016.686 * cos(latitude * .pi / 180)
            / Double(4_096 << buildingZoom)
        let minimumAreaUnits = 25.0 / max(0.01, metresPerUnit * metresPerUnit)
        var candidates: [(area: Double, points: [OfflineMapPointE6])] = []
        for feature in layer.features where feature.type == 3 {
            for ring in MVTParser.decodeRings(feature.geometry) {
                let area = abs(MVTParser.signedArea(ring))
                guard area >= minimumAreaUnits else { continue }
                var points: [OfflineMapPointE6] = []
                points.reserveCapacity(ring.count)
                for coordinate in ring {
                    let gcj = wgs84(zoom: buildingZoom, tileX: tile.x, tileY: tile.y,
                                    x: coordinate.x, y: coordinate.y, extent: layer.extent)
                    let point = OfflineMapPointE6(
                        latitudeE6: Int32((gcj.latitudeDeg * 1_000_000).rounded()),
                        longitudeE6: Int32((gcj.longitudeDeg * 1_000_000).rounded())
                    )
                    if points.last != point { points.append(point) }
                }
                guard points.count >= 3, points.first != points.last else { continue }
                candidates.append((area: area, points: points))
            }
        }
        // Larger footprints first: they survive the point budget and match the
        // phone-side ranking that prefers visually dominant buildings.
        candidates.sort { $0.area > $1.area }
        var result: [OfflineMapBuilding] = []
        var pointBudget = 60_000
        for candidate in candidates {
            guard result.count < 3_000, pointBudget >= 4 else { break }
            let points = simplified(candidate.points, budget: min(64, pointBudget))
            guard points.count >= 3 else { continue }
            pointBudget -= points.count
            result.append(OfflineMapBuilding(
                osmWayID: nil, name: nil, buildingClass: "generic", points: points))
        }
        return result
    }

    /// Uniform decimation keeps the outline recognisable while bounding the
    /// bytes that are cached and later trimmed by the BLE scene window.
    private static func simplified(
        _ points: [OfflineMapPointE6],
        budget: Int
    ) -> [OfflineMapPointE6] {
        guard budget >= 3, points.count > budget else { return points }
        let step = Double(points.count) / Double(budget)
        var result: [OfflineMapPointE6] = []
        result.reserveCapacity(budget)
        var position = 0.0
        while result.count < budget {
            result.append(points[min(points.count - 1, Int(position))])
            position += step
        }
        return result
    }

    private static func tileLatitude(_ tile: BuildingTileID) -> Double {
        let count = Double(1 << buildingZoom)
        let north = atan(sinh(.pi * (1 - 2 * Double(tile.y) / count))) * 180 / .pi
        let south = atan(sinh(.pi * (1 - 2 * Double(tile.y + 1) / count))) * 180 / .pi
        return (north + south) / 2
    }

    private static func makeDocument(from data: [UInt8], tile: MapTileID) throws -> MapTileDocument {
        let layers = try MVTParser.parse(data)
        let transportation = layers.first { $0.name == "transportation" }
        let names = layers.first { $0.name == "transportation_name" }
        let features = makeFeatures(from: layers, tile: tile)
        var roads: [OfflineMapRoad] = []
        var totalPoints = 0

        func appendRoads(from layer: MVTLayer, namedOnly: Bool) {
            for feature in layer.features where feature.type == 2 {
                let tags = layer.tagMap(feature.tags)
                guard let rawClass = tags["class"], allowedClasses.contains(rawClass) else { continue }
                let name = (tags["name:zh"] ?? tags["name"]).flatMap { value -> String? in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed.utf8.count <= 31 else { return nil }
                    return trimmed
                }
                if namedOnly && name == nil { continue }
                for line in MVTParser.decodeLines(feature.geometry) {
                    var points: [OfflineMapPointE6] = []
                    points.reserveCapacity(line.count)
                    for coordinate in line {
                        let gcj = wgs84(for: tile, x: coordinate.x, y: coordinate.y,
                                        extent: layer.extent)
                        let point = OfflineMapPointE6(
                            latitudeE6: Int32((gcj.latitudeDeg * 1_000_000).rounded()),
                            longitudeE6: Int32((gcj.longitudeDeg * 1_000_000).rounded())
                        )
                        if points.last != point { points.append(point) }
                        if points.count == 2_048 { break }
                    }
                    guard points.count >= 2,
                          totalPoints + points.count <= 120_000,
                          roads.count < 12_000
                    else { return }
                    totalPoints += points.count
                    roads.append(OfflineMapRoad(osmWayID: nil,
                                                roadClass: mapClass(rawClass),
                                                name: name,
                                                points: points))
                }
            }
        }

        // Named segments come from the label layer; the transportation layer
        // supplies the full unnamed geometry. Overlap is harmless because the
        // scene deduplicates identical roads before sending them on BLE.
        if let names { appendRoads(from: names, namedOnly: true) }
        if let transportation { appendRoads(from: transportation, namedOnly: false) }
        guard !roads.isEmpty else { return emptyDocument(tile: tile, features: features) }
        let bounds = tileBoundsWGS84(tile)
        return MapTileDocument(
            schemaVersion: 1,
            coordinateSystem: "GCJ-02",
            tile: tile,
            roads: roads,
            buildings: [],
            source: OfflineMapSource(
                provider: "OpenStreetMap · OpenFreeMap",
                licence: "ODbL-1.0",
                attributionURL: "https://www.openstreetmap.org/copyright",
                retrievedAt: ISO8601DateFormatter().string(from: Date()),
                bboxWGS84: bounds
            ),
            features: features
        )
    }

    private static func emptyDocument(
        tile: MapTileID,
        features: [OfflineMapFeature] = []
    ) -> MapTileDocument {
        MapTileDocument(
            schemaVersion: 1,
            coordinateSystem: "GCJ-02",
            tile: tile,
            roads: [],
            buildings: [],
            source: OfflineMapSource(
                provider: "OpenStreetMap · OpenFreeMap",
                licence: "ODbL-1.0",
                attributionURL: "https://www.openstreetmap.org/copyright",
                retrievedAt: ISO8601DateFormatter().string(from: Date()),
                bboxWGS84: tileBoundsWGS84(tile)
            ),
            features: features
        )
    }

    // MARK: - Water and green polygons (0x21 feature tail)

    /// OpenFreeMap layer names that feed `MapFeatureClass`. `water` holds lake
    /// and riverbank areas, `park` holds leisure/green landuse; the `waterway`
    /// layer is mostly line geometry, and because the wire feature record has no
    /// polyline variant (ble_protocol.hpp:1052-1065) only its polygon rings —
    /// narrow river strips that OpenFreeMap already turned into areas — qualify.
    private static let featureLayers: [(name: String, featureClass: String)] = [
        ("water", OfflineMapFeature.waterClass),
        ("waterway", OfflineMapFeature.waterClass),
        ("park", OfflineMapFeature.greenClass),
    ]
    /// Ponds smaller than this are a few pixels on the 466 px round panel, yet
    /// every stored ring costs cache bytes and later competes for the shared
    /// 96-point frame budget.
    private static let minimumFeatureAreaM2 = 400.0
    /// Rings are capped well below `kMaxMapSceneFeaturePoints` (96) so at least
    /// three polygons can still share one frame after the phone-side ranking.
    private static let maximumFeaturePoints = 32
    private static let maximumTileFeatures = 48

    private static func makeFeatures(
        from layers: [MVTLayer],
        tile: MapTileID
    ) -> [OfflineMapFeature] {
        let tileCount = pow(2.0, Double(tile.z))
        let bounds = tileBoundsWGS84(tile)
        let latitude = (bounds[1] + bounds[3]) / 2
        var candidates: [(area: Double, featureClass: String, points: [OfflineMapPointE6])] = []
        for (layerName, featureClass) in featureLayers {
            guard let layer = layers.first(where: { $0.name == layerName }) else { continue }
            // One tile unit in metres at the tile centre (same approximation as
            // the z14 building path above).
            let metresPerUnit = 40_075_016.686 * cos(latitude * .pi / 180)
                / (Double(max(1, layer.extent)) * tileCount)
            let minimumAreaUnits = minimumFeatureAreaM2 / max(0.000_1, metresPerUnit * metresPerUnit)
            for feature in layer.features where feature.type == 3 {
                for ring in MVTParser.decodeRings(feature.geometry) {
                    // Exterior rings only: holes wind the other way in the
                    // y-down tile space, so `signedArea` is negative.
                    let area = MVTParser.signedArea(ring)
                    guard area > 0, area >= minimumAreaUnits else { continue }
                    var points: [OfflineMapPointE6] = []
                    points.reserveCapacity(ring.count)
                    for coordinate in ring {
                        let gcj = wgs84(for: tile, x: coordinate.x, y: coordinate.y,
                                        extent: layer.extent)
                        let point = OfflineMapPointE6(
                            latitudeE6: Int32((gcj.latitudeDeg * 1_000_000).rounded()),
                            longitudeE6: Int32((gcj.longitudeDeg * 1_000_000).rounded())
                        )
                        if points.last != point { points.append(point) }
                    }
                    // Wire rule: a closed ring must NOT repeat its first vertex.
                    if points.count >= 2, points.first == points.last { points.removeLast() }
                    let outline = simplified(points, budget: maximumFeaturePoints)
                    guard outline.count >= 3, outline.first != outline.last else { continue }
                    candidates.append((area: area, featureClass: featureClass, points: outline))
                }
            }
        }
        // Biggest areas first: they are the polygons a rider actually notices,
        // and the phone-side ranking keeps that order when it trims the frame.
        candidates.sort { $0.area > $1.area }
        var result: [OfflineMapFeature] = []
        var seen = Set<String>()
        var pointBudget = 2_000
        for candidate in candidates.prefix(maximumTileFeatures) {
            guard result.count < maximumTileFeatures, pointBudget >= 3 else { break }
            let points = Array(candidate.points.prefix(min(maximumFeaturePoints, pointBudget)))
            guard points.count >= 3, let first = points.first, let last = points.last,
                  first != last
            else { continue }
            // Neighbouring tiles clip the same lake differently, so only exact
            // repeats inside one tile are merged here.
            let key = "\(candidate.featureClass)-\(points.count)-" +
                "\(first.latitudeE6).\(first.longitudeE6)-\(last.latitudeE6).\(last.longitudeE6)"
            guard seen.insert(key).inserted else { continue }
            pointBudget -= points.count
            result.append(OfflineMapFeature(featureClass: candidate.featureClass, points: points))
        }
        return result
    }

    private static func wgs84(for tile: MapTileID, x: Double, y: Double, extent: Int) -> GCJ02Point {
        wgs84(zoom: tile.z, tileX: tile.x, tileY: tile.y, x: x, y: y, extent: extent)
    }

    private static func wgs84(
        zoom: Int, tileX: Int, tileY: Int, x: Double, y: Double, extent: Int
    ) -> GCJ02Point {
        let count = pow(2.0, Double(zoom))
        let scale = Double(max(1, extent))
        let longitude = (Double(tileX) + x / scale) / count * 360 - 180
        let latitude = atan(sinh(.pi * (1 - 2 * (Double(tileY) + y / scale) / count)))
            * 180 / .pi
        return ChinaCoordinateTransform.wgs84ToGCJ02(
            WGS84Point(longitudeDeg: longitude, latitudeDeg: latitude)
        )
    }

    private static func tileBoundsWGS84(_ tile: MapTileID) -> [Double] {
        let count = pow(2.0, Double(tile.z))
        let west = Double(tile.x) / count * 360 - 180
        let east = Double(tile.x + 1) / count * 360 - 180
        let north = atan(sinh(.pi * (1 - 2 * Double(tile.y) / count))) * 180 / .pi
        let south = atan(sinh(.pi * (1 - 2 * Double(tile.y + 1) / count))) * 180 / .pi
        return [west, south, east, north]
    }

    private static func mapClass(_ raw: String) -> String {
        switch raw {
        case "motorway", "trunk": return "motorway"
        case "primary": return "primary"
        case "secondary": return "secondary"
        case "service": return "service"
        case "tertiary", "minor", "living_street", "unclassified", "residential", "road":
            return "residential"
        default: return "other"
        }
    }
}

enum OSMVectorTileError: LocalizedError {
    case unavailable, invalidTile, noRoads
    case failed(String)
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "暂时无法连接 OpenStreetMap 地图服务，请检查网络后重试"
        case .invalidTile: return "地图范围无效"
        case .noRoads: return "该区域没有可用路网，请换一个城市或区县"
        case .failed(let message): return "地图下载失败：\(message)"
        case .httpStatus(let status):
            return status == 429 ? "地图服务繁忙，请稍后重试" : "地图服务返回错误（\(status)）"
        }
    }
}

// MARK: - Minimal Mapbox Vector Tile reader

private enum MVTError: Error {
    case truncated, invalid
}

private struct MVTProtoReader {
    let bytes: [UInt8]
    var offset = 0

    init(_ data: [UInt8]) { bytes = data }
    var isAtEnd: Bool { offset >= bytes.count }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift >= 64 { throw MVTError.invalid }
        }
        throw MVTError.truncated
    }

    mutating func readKey() throws -> (field: Int, wire: Int) {
        let key = try readVarint()
        return (Int(key >> 3), Int(key & 0x7))
    }

    mutating func skip(wire: Int) throws {
        switch wire {
        case 0: _ = try readVarint()
        case 1: offset += 8
        case 2: offset += Int(try readVarint())
        case 5: offset += 4
        default: throw MVTError.invalid
        }
        guard offset <= bytes.count else { throw MVTError.truncated }
    }

    mutating func readBytes() throws -> [UInt8] {
        let length = Int(try readVarint())
        guard length >= 0, offset + length <= bytes.count else { throw MVTError.truncated }
        let slice = Array(bytes[offset ..< offset + length])
        offset += length
        return slice
    }

    mutating func readString() throws -> String {
        String(decoding: try readBytes(), as: UTF8.self)
    }

    mutating func readPackedUInt32() throws -> [UInt32] {
        var reader = MVTProtoReader(try readBytes())
        var values: [UInt32] = []
        while !reader.isAtEnd {
            values.append(UInt32(truncatingIfNeeded: try reader.readVarint()))
        }
        return values
    }
}

private struct MVTFeature {
    let tags: [UInt32]
    let type: UInt64
    let geometry: [UInt32]
}

private struct MVTLayer {
    var name = ""
    var extent = 4_096
    var keys: [String] = []
    var values: [String?] = []
    var features: [MVTFeature] = []

    func tagMap(_ raw: [UInt32]) -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index + 1 < raw.count {
            let key = Int(raw[index])
            let value = Int(raw[index + 1])
            index += 2
            if key < keys.count, value < values.count, let text = values[value] {
                result[keys[key]] = text
            }
        }
        return result
    }
}

private enum MVTParser {
    struct TileCoordinate {
        let x: Double
        let y: Double
    }

    static func parse(_ data: [UInt8]) throws -> [MVTLayer] {
        var reader = MVTProtoReader(data)
        var layers: [MVTLayer] = []
        while !reader.isAtEnd {
            let (field, wire) = try reader.readKey()
            if field == 3, wire == 2 {
                layers.append(try parseLayer(try reader.readBytes()))
            } else {
                try reader.skip(wire: wire)
            }
        }
        return layers
    }

    static func decodeLines(_ geometry: [UInt32]) -> [[TileCoordinate]] {
        var lines: [[TileCoordinate]] = []
        var current: [TileCoordinate] = []
        var x = 0
        var y = 0
        var index = 0
        while index < geometry.count {
            let command = Int(geometry[index])
            index += 1
            let id = command & 0x7
            let count = command >> 3
            switch id {
            case 1:
                if current.count >= 2 { lines.append(current) }
                current = []
                for _ in 0 ..< count where index + 1 < geometry.count {
                    x += zigzag(geometry[index])
                    y += zigzag(geometry[index + 1])
                    index += 2
                    current.append(TileCoordinate(x: Double(x), y: Double(y)))
                }
            case 2:
                for _ in 0 ..< count where index + 1 < geometry.count {
                    x += zigzag(geometry[index])
                    y += zigzag(geometry[index + 1])
                    index += 2
                    current.append(TileCoordinate(x: Double(x), y: Double(y)))
                }
            case 7:
                if let first = current.first, current.count >= 2 { current.append(first) }
            default:
                return lines
            }
        }
        if current.count >= 2 { lines.append(current) }
        return lines
    }

    /// Polygon rings: MoveTo starts a ring, LineTo extends it and ClosePath
    /// ends it. Rings are left open; the BLE map scene requires the first
    /// vertex to appear exactly once.
    static func decodeRings(_ geometry: [UInt32]) -> [[TileCoordinate]] {
        var rings: [[TileCoordinate]] = []
        var current: [TileCoordinate] = []
        var x = 0
        var y = 0
        var index = 0
        while index < geometry.count {
            let command = Int(geometry[index])
            index += 1
            let id = command & 0x7
            let count = command >> 3
            switch id {
            case 1:
                if current.count >= 3 { rings.append(current) }
                current = []
                for _ in 0 ..< count where index + 1 < geometry.count {
                    x += zigzag(geometry[index])
                    y += zigzag(geometry[index + 1])
                    index += 2
                    current.append(TileCoordinate(x: Double(x), y: Double(y)))
                }
            case 2:
                for _ in 0 ..< count where index + 1 < geometry.count {
                    x += zigzag(geometry[index])
                    y += zigzag(geometry[index + 1])
                    index += 2
                    current.append(TileCoordinate(x: Double(x), y: Double(y)))
                }
            case 7:
                if current.count >= 3 {
                    rings.append(current)
                    current = []
                }
            default:
                return rings
            }
        }
        if current.count >= 3 { rings.append(current) }
        return rings
    }

    /// Shoelace area in tile units. Exterior rings are clockwise in the
    /// y-down tile space, which yields a positive value; holes are negative.
    static func signedArea(_ ring: [TileCoordinate]) -> Double {
        guard ring.count >= 3 else { return 0 }
        var twice = 0.0
        for index in ring.indices {
            let a = ring[index]
            let b = ring[(index + 1) % ring.count]
            twice += a.x * b.y - b.x * a.y
        }
        return twice / 2
    }

    private static func zigzag(_ value: UInt32) -> Int {
        Int(value >> 1) ^ -Int(value & 1)
    }

    private static func parseLayer(_ data: [UInt8]) throws -> MVTLayer {
        var reader = MVTProtoReader(data)
        var layer = MVTLayer()
        var rawFeatures: [[UInt8]] = []
        while !reader.isAtEnd {
            let (field, wire) = try reader.readKey()
            switch (field, wire) {
            case (1, 2): layer.name = try reader.readString()
            case (2, 2): rawFeatures.append(try reader.readBytes())
            case (3, 2): layer.keys.append(try reader.readString())
            case (4, 2): layer.values.append(try parseValue(try reader.readBytes()))
            case (5, 0): layer.extent = Int(try reader.readVarint())
            default: try reader.skip(wire: wire)
            }
        }
        for raw in rawFeatures {
            layer.features.append(try parseFeature(raw))
        }
        return layer
    }

    private static func parseValue(_ data: [UInt8]) throws -> String? {
        var reader = MVTProtoReader(data)
        while !reader.isAtEnd {
            let (field, wire) = try reader.readKey()
            if field == 1, wire == 2 { return try reader.readString() }
            try reader.skip(wire: wire)
        }
        return nil
    }

    private static func parseFeature(_ data: [UInt8]) throws -> MVTFeature {
        var reader = MVTProtoReader(data)
        var tags: [UInt32] = []
        var type: UInt64 = 0
        var geometry: [UInt32] = []
        while !reader.isAtEnd {
            let (field, wire) = try reader.readKey()
            switch (field, wire) {
            case (2, 2): tags = try reader.readPackedUInt32()
            case (2, 0): tags = [UInt32(truncatingIfNeeded: try reader.readVarint())]
            case (3, 0): type = try reader.readVarint()
            case (4, 2): geometry = try reader.readPackedUInt32()
            case (4, 0): geometry = [UInt32(truncatingIfNeeded: try reader.readVarint())]
            default: try reader.skip(wire: wire)
            }
        }
        return MVTFeature(tags: tags, type: type, geometry: geometry)
    }
}
