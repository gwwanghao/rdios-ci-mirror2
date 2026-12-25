import CoreGraphics
import Foundation
import SQLite3
import UIKit

/// T4 卫星影像底图：从随包 `xian-sat-v1.sqlite`（高德卫星影像，GCJ-02，
/// 与 MapScene.viewOrigin / shaanxi-v1.sqlite 同一坐标系）离线拼接 512×512
/// 北向真卫星图，复用 0x2E RasterTileChunk 通路切成 4×4 张 128×128 JPEG 下发。
/// 全程不联网；缺瓦片区域用深色底填充，不会出现黑屏。
enum SatelliteTileRenderer {
    static let mosaicSize = 512
    static let tileSize = 128
    static let grid = 4
    // 0.42 px/m：512px 覆盖 ±609 m，圆屏按 0.86 倍最小缩放只用到 ±475 m，
    // 骑手再偏离瓦片原点 100 m 仍能铺满整屏（此前 0.57 px/m 覆盖不够，
    // 圆屏边缘/旋转后露出马赛克外的底色，看起来就是「卫星图上的黑块」）。
    static let pixelsPerMeterX100: UInt16 = 42
    private static let metersPerDegreeLat = 111_195.0
    private static let webMercatorTileSize = 256.0

    static func render(
        origin: OfflineMapPointE6,
        revision: UInt32,
        databaseURL: URL? = nil
    ) -> OSMRasterMosaic? {
        guard let url = databaseURL ??
                Bundle.main.url(forResource: "xian-sat-v1", withExtension: "sqlite"),
              let store = try? SatelliteTileStore(url: url)
        else { return nil }

        let originLat = Double(origin.latitudeE6) / 1e6
        let originLon = Double(origin.longitudeE6) / 1e6
        let cosLat = cos(originLat * .pi / 180)
        let ppm = Double(pixelsPerMeterX100) / 100
        let center = Double(mosaicSize) / 2

        // 局部等距投影：与固件 map_projection 使用同一 111195 m/deg 常数，
        // 因此卫星像素与蓝线/矢量路网逐像素对齐。
        func canvasPoint(lat: Double, lon: Double) -> CGPoint {
            let eastM = (lon - originLon) * metersPerDegreeLat * cosLat
            let northM = (lat - originLat) * metersPerDegreeLat
            return CGPoint(
                x: CGFloat(center + eastM * ppm),
                y: CGFloat(center - northM * ppm)
            )
        }

        // GCJ-02 经纬度 → 高德影像瓦片像素（瓦片本身按 GCJ-02 做 Web Mercator 切分）。
        func mercatorPixel(lat: Double, lon: Double, zoom: Int) -> CGPoint {
            let n = webMercatorTileSize * Double(1 << zoom)
            let x = (lon + 180.0) / 360.0 * n
            let latRad = lat * .pi / 180.0
            let y = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) / 2.0 * n
            return CGPoint(x: x, y: y)
        }

        func geodetic(mercatorX: Double, mercatorY: Double, zoom: Int) -> (Double, Double) {
            let n = webMercatorTileSize * Double(1 << zoom)
            let lon = mercatorX / n * 360.0 - 180.0
            let lat = atan(sinh(.pi * (1.0 - 2.0 * mercatorY / n))) * 180.0 / .pi
            return (lat, lon)
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: mosaicSize, height: mosaicSize), format: format)
        let image = renderer.image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor(red: 0.075, green: 0.098, blue: 0.125, alpha: 1).cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: mosaicSize, height: mosaicSize))

            // 先铺 z16（覆盖广），再用 z17（核心区高清）覆盖；
            // 每块按四角经纬度投影到画布矩形，避免简单的整块缩放造成接缝错位。
            for zoom in [16, 17] {
                // 马赛克旋转后四角半径 = 512*√2/2 px，整块都要有瓦片，
                // 否则地图旋转到 45° 时边角露底。
                let halfMeters = (Double(mosaicSize) * 0.70711 + 8.0) / ppm
                let latSpan = halfMeters / metersPerDegreeLat
                let lonSpan = halfMeters / (metersPerDegreeLat * cosLat)
                let nw = mercatorPixel(
                    lat: originLat + latSpan, lon: originLon - lonSpan, zoom: zoom)
                let se = mercatorPixel(
                    lat: originLat - latSpan, lon: originLon + lonSpan, zoom: zoom)
                let tx0 = Int(floor(nw.x / webMercatorTileSize)) - 1
                let tx1 = Int(floor(se.x / webMercatorTileSize)) + 1
                let ty0 = Int(floor(nw.y / webMercatorTileSize)) - 1
                let ty1 = Int(floor(se.y / webMercatorTileSize)) + 1

                guard tx0 <= tx1, ty0 <= ty1 else { continue }
                for ty in ty0 ... ty1 {
                    for tx in tx0 ... tx1 {
                        guard let data = store.tile(zoom: zoom, x: tx, y: ty),
                              let tile = UIImage(data: data)?.cgImage
                        else { continue }
                        let tl = geodetic(
                            mercatorX: Double(tx) * webMercatorTileSize,
                            mercatorY: Double(ty) * webMercatorTileSize, zoom: zoom)
                        let br = geodetic(
                            mercatorX: Double(tx + 1) * webMercatorTileSize,
                            mercatorY: Double(ty + 1) * webMercatorTileSize, zoom: zoom)
                        let pTL = canvasPoint(lat: tl.0, lon: tl.1)
                        let pBR = canvasPoint(lat: br.0, lon: br.1)
                        let rect = CGRect(
                            x: pTL.x, y: pTL.y,
                            width: pBR.x - pTL.x, height: pBR.y - pTL.y)
                        cg.draw(tile, in: rect)
                    }
                }
            }

            let attribution = "影像 © 高德地图"
            NSString(string: attribution).draw(
                at: CGPoint(x: 8, y: mosaicSize - 15),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 7, weight: .medium),
                    .foregroundColor: UIColor.white,
                    .strokeColor: UIColor(white: 0, alpha: 0.7),
                    .strokeWidth: -2.0,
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
                // 0.48：卫星图本身低频，肉眼差异很小，BLE 流量省约三成。
                tiles.append(UIImage(cgImage: crop).jpegData(compressionQuality: 0.48))
            }
        }
        return OSMRasterMosaic(
            revision: revision,
            origin: origin,
            pixelsPerMeterX100: pixelsPerMeterX100,
            tiles: tiles
        )
    }
}

private final class SatelliteTileStore {
    private var db: OpaquePointer?

    init?(url: URL) {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else { return nil }
        self.db = db
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    func tile(zoom: Int, x: Int, y: Int) -> Data? {
        let sql = "SELECT data FROM tiles WHERE z=?1 AND x=?2 AND y=?3 LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(zoom))
        sqlite3_bind_int(stmt, 2, Int32(x))
        sqlite3_bind_int(stmt, 3, Int32(y))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let ptr = sqlite3_column_blob(stmt, 0)
        let count = Int(sqlite3_column_bytes(stmt, 0))
        guard let ptr, count > 0 else { return nil }
        return Data(bytes: ptr, count: count)
    }
}
