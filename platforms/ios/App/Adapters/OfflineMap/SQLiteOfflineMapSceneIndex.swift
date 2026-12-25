import Foundation
import SQLite3
import UIKit

enum SQLiteOfflineMapError: Error, Equatable {
    case cannotOpen(Int32)
    case invalidSchema
    case prepareFailed(Int32)
}

/// Read-only repository for a full-city `shaanxi-v1.sqlite` pack.
///
/// R-tree only narrows candidates. The shared in-memory selector performs the
/// exact circular clip, visual-priority ordering and BLE capacity limits, so a
/// generated city pack and the bundled OSM fixture behave identically.
final class SQLiteOfflineMapSceneIndex: OfflineMapSceneQuerying, @unchecked Sendable {
    private let database: OpaquePointer
    /// Optional water / green polygon pack (`xian-water-v1.sqlite`), located
    /// beside the road pack or in the app bundle. When absent the MapScene
    /// feature tail is simply omitted and everything else keeps working.
    private let featureDatabase: OpaquePointer?
    private let lock = NSLock()
    /// Optional road names arrived after the original v1 packs. Older bundles
    /// keep working by selecting NULL in the same column position.
    private let hasRoadNames: Bool

    init(url: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path,
            &handle,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
            nil
        )
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw SQLiteOfflineMapError.cannotOpen(result)
        }
        database = handle
        featureDatabase = Self.openFeatureDatabase(alongside: url)
        do {
            guard try Self.metadataValue("schema_version", database: handle) == "1",
                  try Self.metadataValue("coordinate_system", database: handle) == "GCJ-02",
                  sqlite3_user_version(handle) == 1
            else { throw SQLiteOfflineMapError.invalidSchema }
            hasRoadNames = try Self.hasColumn("name", table: "roads", database: handle)
        } catch {
            sqlite3_close(handle)
            if let featureDatabase { sqlite3_close(featureDatabase) }
            throw error
        }
    }

    /// Opens the optional `xian-water-v1.sqlite` companion pack. Missing or
    /// corrupt packs are non-fatal (the firmware draws no water/green, as
    /// before), so this never throws.
    private static func openFeatureDatabase(alongside mainURL: URL) -> OpaquePointer? {
        var candidates: [URL] = [
            mainURL.deletingLastPathComponent()
                .appendingPathComponent("xian-water-v1.sqlite")
        ]
        if let bundled = Bundle.main.url(
            forResource: "xian-water-v1", withExtension: "sqlite"
        ) {
            candidates.append(bundled)
        }
        for url in candidates
        where FileManager.default.fileExists(atPath: url.path) {
            var handle: OpaquePointer?
            let opened = sqlite3_open_v2(
                url.path, &handle,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil
            )
            guard opened == SQLITE_OK, let handle else {
                if let handle { sqlite3_close(handle) }
                continue
            }
            let version = try? Self.metadataValue("schema_version", database: handle)
            let system = try? Self.metadataValue("coordinate_system", database: handle)
            if version == "1", system == "GCJ-02" {
                return handle
            }
            sqlite3_close(handle)
        }
        return nil
    }

    private static func hasColumn(
        _ column: String,
        table: String,
        database: OpaquePointer
    ) throws -> Bool {
        var statement: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM pragma_table_info('\(table)') WHERE name = ?1"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw SQLiteOfflineMapError.prepareFailed(sqlite3_errcode(database)) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, column, -1, sqliteTransient)
        return sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) > 0
    }

    deinit {
        sqlite3_close(database)
        if let featureDatabase { sqlite3_close(featureDatabase) }
    }

    func query(
        around origin: OfflineMapPointE6,
        radiusM: UInt16,
        revision: UInt32,
        priorities: [OfflineMapPointE6]
    ) -> OfflineMapSceneWindow {
        lock.lock()
        defer { lock.unlock() }

        let radius = UInt16(max(100, min(1500, radiusM)))
        let bounds = Self.queryBounds(origin: origin, radiusM: Double(radius))
        do {
            // The broad R-tree query is capped. Query each local neighbourhood
            // too, so a dense district cannot crowd the focus out of the input.
            var roads = Set(try loadRoadCandidates(bounds: bounds, origin: origin))
            var buildings = Set(try loadBuildingCandidates(bounds: bounds, origin: origin))
            var features = Set(try loadFeatureCandidates(bounds: bounds, origin: origin))
            for anchor in [origin] + priorities {
                let local = Self.queryBounds(origin: anchor, radiusM: 350)
                roads.formUnion(try loadRoadCandidates(bounds: local, origin: anchor))
                buildings.formUnion(try loadBuildingCandidates(bounds: local, origin: anchor))
                features.formUnion(try loadFeatureCandidates(bounds: local, origin: anchor))
            }
            let document = OfflineMapSceneDocument(
                schemaVersion: 1,
                coordinateSystem: "GCJ-02",
                sceneRevision: revision,
                viewOrigin: origin,
                radiusM: radius,
                roads: Array(roads),
                buildings: Array(buildings),
                source: OfflineMapSource(
                    provider: "offline-sqlite",
                    licence: "see metadata",
                    attributionURL: "",
                    retrievedAt: "",
                    bboxWGS84: nil
                ),
                features: Array(features)
            )
            return InMemoryOfflineMapSceneIndex(document: document).query(
                around: origin,
                radiusM: radius,
                revision: revision,
                priorities: priorities
            )
        } catch {
            // A damaged or concurrently replaced pack must never poison the
            // navigation stream. An empty, correctly revisioned scene clears
            // stale geometry on the device while the route itself continues.
            return OfflineMapSceneWindow(
                revision: revision,
                origin: origin,
                radiusM: radius,
                roads: [],
                buildings: []
            )
        }
    }

    private struct QueryBounds {
        let minimumLatitudeE6: Int32
        let maximumLatitudeE6: Int32
        let minimumLongitudeE6: Int32
        let maximumLongitudeE6: Int32
    }

    private func loadRoadCandidates(
        bounds: QueryBounds,
        origin: OfflineMapPointE6
    ) throws -> [OfflineMapRoad] {
        let sql = """
        SELECT r.osm_way_id, r.class, \(hasRoadNames ? "r.name" : "NULL"), r.points
        FROM road_rtree AS x
        JOIN roads AS r ON r.id = x.id
        WHERE x.max_lat_e6 >= ?1 AND x.min_lat_e6 <= ?2
          AND x.max_lon_e6 >= ?3 AND x.min_lon_e6 <= ?4
        ORDER BY
          CASE r.class
            WHEN 1 THEN 0 WHEN 2 THEN 1 WHEN 0 THEN 2
            WHEN 3 THEN 3 WHEN 4 THEN 4 ELSE 5
          END,
          abs(((r.min_lat_e6 + r.max_lat_e6) / 2) - ?5) +
          abs(((r.min_lon_e6 + r.max_lon_e6) / 2) - ?6),
          r.id
        LIMIT 512
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        Self.bind(bounds, origin: origin, to: statement)

        var result: [OfflineMapRoad] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let points = Self.decodePoints(statement: statement, column: 3),
                  points.count >= 2
            else { continue }
            let rawName = sqlite3_column_text(statement, 2)
            result.append(OfflineMapRoad(
                osmWayID: sqlite3_column_type(statement, 0) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 0),
                roadClass: Self.roadClass(sqlite3_column_int(statement, 1)),
                name: rawName.map { String(cString: $0) },
                points: points
            ))
        }
        return result
    }

    /// T4 raster 底图：取出窗口内全部 OSM 道路几何（上限 4096 条），不做
    /// MapScene 的 40 条/240 点 BLE 容量裁剪，供手机本地离线渲染 JPEG 瓦片。
    func rasterRoads(origin: OfflineMapPointE6, radiusM: Double) -> [OfflineMapRoad] {
        let bounds = Self.queryBounds(origin: origin, radiusM: radiusM)
        let sql = """
        SELECT r.osm_way_id, r.class, \(hasRoadNames ? "r.name" : "NULL"), r.points
        FROM road_rtree AS x
        JOIN roads AS r ON r.id = x.id
        WHERE x.max_lat_e6 >= ?1 AND x.min_lat_e6 <= ?2
          AND x.max_lon_e6 >= ?3 AND x.min_lon_e6 <= ?4
        ORDER BY r.class DESC, r.id
        LIMIT 4096
        """
        guard let statement = try? prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        Self.bind(bounds, origin: origin, to: statement)
        var result: [OfflineMapRoad] = []
        result.reserveCapacity(512)
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let points = Self.decodePoints(statement: statement, column: 3),
                  points.count >= 2
            else { continue }
            let rawName = sqlite3_column_text(statement, 2)
            result.append(OfflineMapRoad(
                osmWayID: sqlite3_column_type(statement, 0) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 0),
                roadClass: Self.roadClass(sqlite3_column_int(statement, 1)),
                name: rawName.map { String(cString: $0) },
                points: points
            ))
        }
        return result
    }

    private func loadBuildingCandidates(
        bounds: QueryBounds,
        origin: OfflineMapPointE6
    ) throws -> [OfflineMapBuilding] {
        let sql = """
        SELECT b.osm_way_id, b.name, b.class, b.points
        FROM building_rtree AS x
        JOIN buildings AS b ON b.id = x.id
        WHERE x.max_lat_e6 >= ?1 AND x.min_lat_e6 <= ?2
          AND x.max_lon_e6 >= ?3 AND x.min_lon_e6 <= ?4
        ORDER BY
          abs(((b.min_lat_e6 + b.max_lat_e6) / 2) - ?5) +
          abs(((b.min_lon_e6 + b.max_lon_e6) / 2) - ?6),
          ((b.max_lat_e6 - b.min_lat_e6) * (b.max_lon_e6 - b.min_lon_e6)) DESC,
          b.id
        LIMIT 512
        """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        Self.bind(bounds, origin: origin, to: statement)

        var result: [OfflineMapBuilding] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let points = Self.decodePoints(statement: statement, column: 3),
                  points.count >= 3,
                  points.first != points.last
            else { continue }
            let rawName = sqlite3_column_text(statement, 1)
            result.append(OfflineMapBuilding(
                osmWayID: sqlite3_column_type(statement, 0) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(statement, 0),
                name: rawName.map { String(cString: $0) },
                buildingClass: Self.buildingClass(sqlite3_column_int(statement, 2)),
                points: points
            ))
        }
        return result
    }

    /// Water / green polygons from the optional `xian-water-v1.sqlite` pack
    /// (GCJ-02, same datum as roads). Class 0 → "water", 1 → "green".
    private func loadFeatureCandidates(
        bounds: QueryBounds,
        origin: OfflineMapPointE6
    ) throws -> [OfflineMapFeature] {
        guard let featureDatabase else { return [] }
        let sql = """
        SELECT f.class, f.points
        FROM features AS f
        WHERE f.max_lat_e6 >= ?1 AND f.min_lat_e6 <= ?2
          AND f.max_lon_e6 >= ?3 AND f.min_lon_e6 <= ?4
        ORDER BY
          abs(((f.min_lat_e6 + f.max_lat_e6) / 2) - ?5) +
          abs(((f.min_lon_e6 + f.max_lon_e6) / 2) - ?6),
          f.area_m2 DESC
        LIMIT 128
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(featureDatabase, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { return [] }
        defer { sqlite3_finalize(statement) }
        Self.bind(bounds, origin: origin, to: statement)

        var result: [OfflineMapFeature] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard var points = Self.decodePoints(statement: statement, column: 1),
                  points.count >= 3
            else { continue }
            // Wire invariant: the ring must not repeat its first vertex.
            if points.count >= 2, points.first == points.last { points.removeLast() }
            guard points.count >= 3 else { continue }
            result.append(OfflineMapFeature(
                featureClass: sqlite3_column_int(statement, 0) == 0
                    ? OfflineMapFeature.waterClass : OfflineMapFeature.greenClass,
                points: points
            ))
        }
        return result
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw SQLiteOfflineMapError.prepareFailed(result)
        }
        return statement
    }

    private static func metadataValue(
        _ key: String,
        database: OpaquePointer
    ) throws -> String? {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(
            database,
            "SELECT value FROM metadata WHERE key = ?1",
            -1,
            &statement,
            nil
        )
        guard result == SQLITE_OK, let statement else {
            throw SQLiteOfflineMapError.prepareFailed(result)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, sqliteTransient)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0)
        else { return nil }
        return String(cString: value)
    }

    private static func bind(
        _ bounds: QueryBounds,
        origin: OfflineMapPointE6,
        to statement: OpaquePointer
    ) {
        sqlite3_bind_int(statement, 1, bounds.minimumLatitudeE6)
        sqlite3_bind_int(statement, 2, bounds.maximumLatitudeE6)
        sqlite3_bind_int(statement, 3, bounds.minimumLongitudeE6)
        sqlite3_bind_int(statement, 4, bounds.maximumLongitudeE6)
        sqlite3_bind_int(statement, 5, origin.latitudeE6)
        sqlite3_bind_int(statement, 6, origin.longitudeE6)
    }

    private static func queryBounds(
        origin: OfflineMapPointE6,
        radiusM: Double
    ) -> QueryBounds {
        let latitudeRadians = Double(origin.latitudeE6) / 1_000_000 * .pi / 180
        let latitudeDelta = Int32(ceil(radiusM / 111_195 * 1_000_000))
        let longitudeDelta = Int32(ceil(
            radiusM / max(1, 111_195 * cos(latitudeRadians)) * 1_000_000
        ))
        return QueryBounds(
            minimumLatitudeE6: origin.latitudeE6 &- latitudeDelta,
            maximumLatitudeE6: origin.latitudeE6 &+ latitudeDelta,
            minimumLongitudeE6: origin.longitudeE6 &- longitudeDelta,
            maximumLongitudeE6: origin.longitudeE6 &+ longitudeDelta
        )
    }

    private static func decodePoints(
        statement: OpaquePointer,
        column: Int32
    ) -> [OfflineMapPointE6]? {
        let byteCount = Int(sqlite3_column_bytes(statement, column))
        guard byteCount >= 8, byteCount.isMultiple(of: 8),
              let raw = sqlite3_column_blob(statement, column)
        else { return nil }
        let bytes = raw.assumingMemoryBound(to: UInt8.self)
        var result: [OfflineMapPointE6] = []
        result.reserveCapacity(byteCount / 8)
        for offset in stride(from: 0, to: byteCount, by: 8) {
            result.append(OfflineMapPointE6(
                latitudeE6: decodeInt32LE(bytes + offset),
                longitudeE6: decodeInt32LE(bytes + offset + 4)
            ))
        }
        return result
    }

    private static func decodeInt32LE(_ bytes: UnsafePointer<UInt8>) -> Int32 {
        Int32(bitPattern:
            UInt32(bytes[0]) |
            UInt32(bytes[1]) << 8 |
            UInt32(bytes[2]) << 16 |
            UInt32(bytes[3]) << 24
        )
    }

    private static func roadClass(_ raw: Int32) -> String {
        switch raw {
        case 0: return "motorway"
        case 1: return "primary"
        case 2: return "secondary"
        case 3: return "residential"
        case 4: return "service"
        default: return "other"
        }
    }

    private static func buildingClass(_ raw: Int32) -> String {
        switch raw {
        case 1: return "landmark"
        case 2: return "parking"
        default: return "generic"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func sqlite3_user_version(_ database: OpaquePointer) -> Int32 {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
          let statement
    else { return -1 }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
    return sqlite3_column_int(statement, 0)
}

// MARK: - T4 OSM 离线包瓦片底图（0x2E RasterTileChunk）

/// 512x512 北向暗色 OSM 底图，切成 4x4 张 128x128 JPEG 分片。
/// 中心 origin 为 GCJ-02（与 MapScene.viewOrigin 同源），
/// pixelsPerMeterX100 为分辨率（57 = 0.57 px/m，对齐固件 kMapPixelsPerMeter）。
struct OSMRasterMosaic {
    let revision: UInt32
    let origin: OfflineMapPointE6
    let pixelsPerMeterX100: UInt16
    /// 行优先（tile_y * 4 + tile_x）的 JPEG 字节，nil 表示该块可跳过。
    let tiles: [Data?]
}

/// 从随包 `shaanxi-v1.sqlite`（OSM PBF，ODbL-1.0）本地渲染瓦片，全程不联网。
/// 固件 0x2E 收到后解码成 RGB565_BE 马赛克，按 map_projection 逆仿射铺在
/// monav / MotoNav 主题路网下面，替代原本的纯黑背景。
enum OSMRasterTileRenderer {
    static let mosaicSize = 512
    static let tileSize = 128
    static let grid = 4
    static let pixelsPerMeterX100: UInt16 = 57

    static func render(
        origin: OfflineMapPointE6,
        revision: UInt32,
        databaseURL: URL? = nil
    ) -> OSMRasterMosaic? {
        guard let url = databaseURL ??
                Bundle.main.url(forResource: "shaanxi-v1", withExtension: "sqlite"),
              let index = try? SQLiteOfflineMapSceneIndex(url: url)
        else { return nil }
        // 512 px / 0.57 px/m ≈ 898 m，容下旋转后的视窗（对角半径 ≈ 635 m）。
        let roads = index.rasterRoads(origin: origin, radiusM: 700)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: mosaicSize, height: mosaicSize), format: format)
        let image = renderer.image { context in
            let cg = context.cgContext
            // 暗色 OSM 底图：与 monav 纯黑 #000000 拉开明显层次，保证在
            // 466px 圆屏经 JPEG→RGB565 量化后仍能一眼看出真实路网。
            cg.setFillColor(UIColor(red: 0.075, green: 0.098, blue: 0.125, alpha: 1).cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: mosaicSize, height: mosaicSize))

            let latRad = Double(origin.latitudeE6) / 1_000_000 * .pi / 180
            let scaleY = 111_195.0 * Double(pixelsPerMeterX100) / 100.0
            let scaleX = scaleY * cos(latRad)
            let center = Double(mosaicSize) / 2
            func project(_ point: OfflineMapPointE6) -> CGPoint {
                CGPoint(
                    x: CGFloat(center + Double(point.longitudeE6 - origin.longitudeE6) / 1e6 * scaleX),
                    y: CGFloat(center - Double(point.latitudeE6 - origin.latitudeE6) / 1e6 * scaleY)
                )
            }

            // 低等级路先画、高等级路压在上面，主干道压住支路接缝。
            let ordered = roads.enumerated().sorted {
                classCode($0.element.roadClass) < classCode($1.element.roadClass)
            }
            var labelCount = 0
            for (_, road) in ordered {
                let code = classCode(road.roadClass)
                let width = lineWidth(code)
                let points = road.points.map(project)
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.setStrokeColor(UIColor(red: 0.13, green: 0.165, blue: 0.21, alpha: 1).cgColor)
                cg.setLineWidth(width + 1.8)
                stroke(points, in: cg)
                cg.setStrokeColor(roadColor(code))
                cg.setLineWidth(width)
                stroke(points, in: cg)

                // 仅在干道上标少量路名，避免 466px 圆屏被密集文字糊掉。
                if code <= 1, labelCount < 28,
                   let name = road.name, !name.isEmpty,
                   let anchor = labelAnchor(points) {
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 8, weight: .medium),
                        .foregroundColor: UIColor(red: 0.78, green: 0.84, blue: 0.92, alpha: 1),
                    ]
                    NSString(string: name).draw(at: anchor, withAttributes: attrs)
                    labelCount += 1
                }
            }
            let attribution = "© OpenStreetMap contributors"
            NSString(string: attribution).draw(
                at: CGPoint(x: 8, y: mosaicSize - 15),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 7),
                    .foregroundColor: UIColor(red: 0.40, green: 0.45, blue: 0.52, alpha: 1),
                ])
        }

        guard let cgImage = image.cgImage else { return nil }
        var tiles: [Data?] = []
        tiles.reserveCapacity(grid * grid)
        for ty in 0 ..< grid {
            for tx in 0 ..< grid {
                let rect = CGRect(x: tx * tileSize, y: ty * tileSize,
                                  width: tileSize, height: tileSize)
                guard let crop = cgImage.cropping(to: rect) else {
                    tiles.append(nil)
                    continue
                }
                tiles.append(UIImage(cgImage: crop).jpegData(compressionQuality: 0.55))
            }
        }
        return OSMRasterMosaic(
            revision: revision,
            origin: origin,
            pixelsPerMeterX100: pixelsPerMeterX100,
            tiles: tiles
        )
    }

    private static func classCode(_ raw: String) -> Int {
        switch raw {
        case "motorway": return 0
        case "primary": return 1
        case "secondary": return 2
        case "residential": return 3
        case "service": return 4
        default: return 5
        }
    }

    private static func lineWidth(_ code: Int) -> CGFloat {
        switch code {
        case 0: return 4.8
        case 1: return 4.0
        case 2: return 3.2
        case 3: return 2.2
        case 4: return 1.6
        default: return 1.2
        }
    }

    private static func roadColor(_ code: Int) -> CGColor {
        switch code {
        case 0: return UIColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1).cgColor
        case 1: return UIColor(red: 0.52, green: 0.60, blue: 0.72, alpha: 1).cgColor
        case 2: return UIColor(red: 0.44, green: 0.52, blue: 0.63, alpha: 1).cgColor
        case 3: return UIColor(red: 0.35, green: 0.42, blue: 0.52, alpha: 1).cgColor
        case 4: return UIColor(red: 0.28, green: 0.34, blue: 0.42, alpha: 1).cgColor
        default: return UIColor(red: 0.24, green: 0.29, blue: 0.36, alpha: 1).cgColor
        }
    }

    private static func stroke(_ points: [CGPoint], in cg: CGContext) {
        guard points.count >= 2 else { return }
        cg.beginPath()
        cg.move(to: points[0])
        for point in points.dropFirst() { cg.addLine(to: point) }
        cg.strokePath()
    }

    private static func labelAnchor(_ points: [CGPoint]) -> CGPoint? {
        guard points.count >= 2 else { return nil }
        let middle = points[points.count / 2]
        guard middle.x > 4, middle.x < CGFloat(mosaicSize - 44),
              middle.y > 4, middle.y < CGFloat(mosaicSize - 20)
        else { return nil }
        return CGPoint(x: middle.x + 3, y: middle.y - 10)
    }
}
