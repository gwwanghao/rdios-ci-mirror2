import Foundation
import MotoNavigationCore

struct RouteTrafficLight: Identifiable, Equatable, Sendable {
    let id: String
    let location: WGS84Point
}

/// AMap's driving response only exposes a red-light count, not positions, so
/// signal locations come from OpenStreetMap's `highway=traffic_signals` nodes.
/// The lookup is best-effort and never blocks route planning.
final class RouteTrafficLightProvider: @unchecked Sendable {
    private static let maximumSpanDegrees = 0.30
    private static let maximumDistanceM = 35.0
    private static let maximumLights = 120
    private static let endpoints = [
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.osm.jp/api/interpreter",
        "https://overpass-api.de/api/interpreter",
    ]

    private let session: URLSession
    private let lock = NSLock()
    private var cache: [String: [RouteTrafficLight]] = [:]

    init(session: URLSession = .shared) {
        self.session = session
    }

    func routeKey(_ route: [GCJ02Point]) -> String {
        guard let first = route.first, let last = route.last else { return "-" }
        return "\(route.count)-\(first.latitudeDeg)-\(first.longitudeDeg)-"
            + "\(last.latitudeDeg)-\(last.longitudeDeg)"
    }

    func cached(for key: String) -> [RouteTrafficLight]? {
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    func fetch(route: [GCJ02Point]) async -> [RouteTrafficLight] {
        let key = routeKey(route)
        if let cached = cached(for: key) { return cached }

        let coordinates = route.map {
            ChinaCoordinateTransform.gcj02ToWGS84($0)
        }
        guard coordinates.count >= 2,
              let first = coordinates.first
        else { return [] }

        var minLatitude = first.latitudeDeg
        var maxLatitude = first.latitudeDeg
        var minLongitude = first.longitudeDeg
        var maxLongitude = first.longitudeDeg
        for point in coordinates.dropFirst() {
            minLatitude = min(minLatitude, point.latitudeDeg)
            maxLatitude = max(maxLatitude, point.latitudeDeg)
            minLongitude = min(minLongitude, point.longitudeDeg)
            maxLongitude = max(maxLongitude, point.longitudeDeg)
        }
        guard maxLatitude - minLatitude <= Self.maximumSpanDegrees,
              maxLongitude - minLongitude <= Self.maximumSpanDegrees
        else { return [] }

        let padding = 0.002
        let query = """
        [out:json][timeout:10];\
        node["highway"="traffic_signals"](\
        \(minLatitude - padding),\(minLongitude - padding),\
        \(maxLatitude + padding),\(maxLongitude + padding));\
        out body;
        """

        for endpoint in Self.endpoints {
            guard let lights = await request(query, endpoint: endpoint, route: coordinates),
                  !lights.isEmpty
            else { continue }
            lock.lock()
            cache[key] = lights
            lock.unlock()
            return lights
        }
        return []
    }

    private func request(
        _ query: String,
        endpoint: String,
        route: [WGS84Point]
    ) async -> [RouteTrafficLight]? {
        guard let url = URL(string: endpoint) else { return nil }
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "data", value: query)]
        guard let body = components.percentEncodedQuery?.data(using: .utf8) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/x-www-form-urlencoded; charset=utf-8",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("moto-gps/1.0 (route traffic lights)",
                         forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200 ..< 300).contains(http.statusCode)
            else { return nil }
            return Self.parse(data, route: route)
        } catch {
            return nil
        }
    }

    private static func parse(_ data: Data, route: [WGS84Point]) -> [RouteTrafficLight] {
        guard let payload = try? JSONDecoder().decode(OverpassResponse.self, from: data)
        else { return [] }
        var found: [(index: Int, light: RouteTrafficLight)] = []
        var seen = Set<String>()
        for element in payload.elements ?? [] {
            guard element.type == "node",
                  let latitude = element.lat,
                  let longitude = element.lon,
                  latitude.isFinite, longitude.isFinite
            else { continue }
            guard let nearest = nearestRouteIndex(
                latitude: latitude, longitude: longitude, route: route
            ), nearest.distanceM <= maximumDistanceM else { continue }

            let identifier = String(format: "%.6f,%.6f", latitude, longitude)
            guard seen.insert(identifier).inserted else { continue }
            found.append((
                nearest.index,
                RouteTrafficLight(
                    id: identifier,
                    location: WGS84Point(longitudeDeg: longitude, latitudeDeg: latitude)
                )
            ))
        }
        found.sort { $0.index < $1.index }
        return found.prefix(maximumLights).map(\.light)
    }

    private static func nearestRouteIndex(
        latitude: Double,
        longitude: Double,
        route: [WGS84Point]
    ) -> (index: Int, distanceM: Double)? {
        // Local equirectangular projection is accurate enough at the tens of
        // metres scale used for snapping a signal to the road.
        let latitudeScale = RoutePolylineGeometry.metresPerDegree
        let longitudeScale = RoutePolylineGeometry.metresPerDegree * cos(latitude * .pi / 180)
        var best: (index: Int, distanceM: Double)?
        for (index, point) in route.enumerated() {
            let dx = (point.longitudeDeg - longitude) * longitudeScale
            let dy = (point.latitudeDeg - latitude) * latitudeScale
            let distance = sqrt(dx * dx + dy * dy)
            if distance < (best?.distanceM ?? .greatestFiniteMagnitude) {
                best = (index, distance)
            }
        }
        return best
    }
}

/// Shared polyline geometry: the same local equirectangular approximation used
/// by `nearestRouteIndex`, exposed so a provider can turn an off-vertex point
/// (a camera, a signal) into an absolute offset along the route, which is the
/// datum `RouteCameras.route_offset_m` and `RouteLights.route_offset_m` require
/// (shared/protocol/ble-navigation-v1.md:554, 581).
///
/// Both arguments must already be in the same datum. AMap returns GCJ-02 for
/// route geometry *and* for its camera points, so `RoutePlan.polyline` (GCJ-02)
/// and its cameras are consistent without any `ChinaCoordinateTransform`; the
/// OpenStreetMap signals above are WGS-84 and get converted before matching.
enum RoutePolylineGeometry {
    struct Vertex {
        let latitudeDeg: Double
        let longitudeDeg: Double
    }

    /// One degree of latitude, used for both axes with a cosine correction.
    static let metresPerDegree = 111_320.0

    static func vertices(_ points: [GCJ02Point]) -> [Vertex] {
        points.map { Vertex(latitudeDeg: $0.latitudeDeg, longitudeDeg: $0.longitudeDeg) }
    }

    static func metres(_ lhs: Vertex, _ rhs: Vertex) -> Double {
        let latitudeScale = metresPerDegree
        let longitudeScale = metresPerDegree * cos(lhs.latitudeDeg * .pi / 180)
        let dy = (rhs.latitudeDeg - lhs.latitudeDeg) * latitudeScale
        let dx = (rhs.longitudeDeg - lhs.longitudeDeg) * longitudeScale
        return sqrt(dx * dx + dy * dy)
    }

    /// Cumulative arc length, so `cumulative[index]` is the distance from the
    /// route origin to `polyline[index]`. Always `polyline.count` entries,
    /// starting at 0, monotonic.
    static func cumulative(_ polyline: [Vertex]) -> [Double] {
        var output = Array(repeating: 0.0, count: polyline.count)
        guard polyline.count > 1 else { return output }
        for index in 1 ..< polyline.count {
            output[index] = output[index - 1] + metres(polyline[index - 1], polyline[index])
        }
        return output
    }

    /// Projects `point` onto the nearest polyline *segment* (not just its
    /// vertices) and returns the absolute route offset of that projection plus
    /// the perpendicular distance to it. `cumulative` must come from
    /// `cumulative(_:)` over the same polyline.
    static func nearest(
        _ point: Vertex,
        polyline: [Vertex],
        cumulative: [Double]
    ) -> (offsetM: Double, distanceM: Double)? {
        guard polyline.count >= 2, cumulative.count == polyline.count else { return nil }
        guard point.latitudeDeg.isFinite, point.longitudeDeg.isFinite else { return nil }
        let latitudeScale = metresPerDegree
        let longitudeScale = max(1_000, metresPerDegree * cos(point.latitudeDeg * .pi / 180))
        func localX(_ vertex: Vertex) -> Double { (vertex.longitudeDeg - point.longitudeDeg) * longitudeScale }
        func localY(_ vertex: Vertex) -> Double { (vertex.latitudeDeg - point.latitudeDeg) * latitudeScale }
        var best: (offsetM: Double, distanceM: Double)?
        for index in 1 ..< polyline.count {
            let ax = localX(polyline[index - 1]), ay = localY(polyline[index - 1])
            let bx = localX(polyline[index]), by = localY(polyline[index])
            let dx = bx - ax, dy = by - ay
            let lengthSquared = dx * dx + dy * dy
            let ratio = lengthSquared == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / lengthSquared))
            let distance = hypot(ax + ratio * dx, ay + ratio * dy)
            guard distance < (best?.distanceM ?? .greatestFiniteMagnitude) else { continue }
            best = (
                offsetM: cumulative[index - 1]
                    + ratio * max(0, cumulative[index] - cumulative[index - 1]),
                distanceM: distance
            )
        }
        return best
    }
}

private struct OverpassResponse: Decodable {
    let elements: [Element]?

    struct Element: Decodable {
        let type: String?
        let id: Int64?
        let lat: Double?
        let lon: Double?
    }
}
