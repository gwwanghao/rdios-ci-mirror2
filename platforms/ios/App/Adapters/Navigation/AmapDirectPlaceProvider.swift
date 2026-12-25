import Foundation
import MotoNavigationCore

struct PlaceSearchResult: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let address: String
    let city: String
    let district: String
    let displayArea: String
    let location: WGS84Point
    let distanceM: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case address
        case city
        case district
        case displayArea = "display_area"
        case location
        case distanceM = "distance_m"
    }
}

/// Searches POIs directly against AMap's Web service API using the rider's
/// own key. Results are converted back to WGS84 so the navigation core keeps
/// its coordinate contract.
final class AmapDirectPlaceProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var apiKey: String
    private let session: URLSession

    private static let maximumResults = 12
    private static let nearbyRadiusM = 50_000

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func updateKey(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        apiKey = key
    }

    private var currentKey: String {
        lock.lock()
        defer { lock.unlock() }
        return apiKey
    }

    func search(keywords: String, near origin: WGS84Point? = nil) async throws -> [PlaceSearchResult] {
        let query = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { return [] }

        guard let origin, origin.isValid, origin.coordinateSystem == "WGS84" else {
            return try await fetchPlaces(keywords: query, origin: nil, around: false)
        }

        // AMap's nearby search can return a loosely related local POI (for
        // example "外滩汇" in Xi'an for "上海外滩"), which used to suppress the
        // nationwide fallback entirely. Query both scopes and merge them:
        // nearby matches first, then anything else in the country.
        let results = await withTaskGroup(
            of: (Bool, [PlaceSearchResult]?).self,
            returning: [PlaceSearchResult]?.self
        ) { group in
            group.addTask { [self] in
                (true, try? await fetchPlaces(keywords: query, origin: origin, around: true))
            }
            group.addTask { [self] in
                (false, try? await fetchPlaces(keywords: query, origin: origin, around: false))
            }
            var local: [PlaceSearchResult]?
            var nationwide: [PlaceSearchResult]?
            for await (isLocal, places) in group {
                if isLocal { local = places } else { nationwide = places }
            }
            if local == nil, nationwide == nil { return nil }
            return Self.merge(local ?? [], nationwide ?? [])
        }
        guard let results else { throw AmapDirectError.invalidResponse }
        return results
    }

    /// Nearer matches first, then nationwide results not already listed.
    private static func merge(
        _ local: [PlaceSearchResult],
        _ nationwide: [PlaceSearchResult]
    ) -> [PlaceSearchResult] {
        var seen = Set<String>()
        var merged: [PlaceSearchResult] = []
        for place in local + nationwide {
            let key = place.id.isEmpty
                ? "\(place.name)|\(place.location.longitudeDeg)|\(place.location.latitudeDeg)"
                : place.id
            guard seen.insert(key).inserted else { continue }
            merged.append(place)
            if merged.count >= 20 { break }
        }
        return merged
    }

    /// Lightweight key check used by the settings screen. `/v3/ip` does not
    /// consume place-search quota.
    static func validate(apiKey: String, session: URLSession = .shared) async throws -> Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AmapDirectError.missingKey }
        guard var components = URLComponents(string: "https://restapi.amap.com/v3/ip") else {
            throw AmapDirectError.invalidEndpoint
        }
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components.url else { throw AmapDirectError.invalidEndpoint }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw AmapDirectError.invalidResponse
        }
        let payload = try JSONDecoder().decode(AmapStatusPayload.self, from: data)
        guard payload.status == "1" else {
            throw AmapDirectError.api(
                code: payload.infocode ?? "UNKNOWN",
                message: payload.info ?? "高德 Key 无效"
            )
        }
        return true
    }

    private func fetchPlaces(
        keywords: String,
        origin: WGS84Point?,
        around: Bool
    ) async throws -> [PlaceSearchResult] {
        let key = currentKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AmapDirectError.missingKey }

        let endpoint = around
            ? "https://restapi.amap.com/v5/place/around"
            : "https://restapi.amap.com/v5/place/text"
        guard var components = URLComponents(string: endpoint) else {
            throw AmapDirectError.invalidEndpoint
        }
        var items = [
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "keywords", value: String(keywords.prefix(80))),
            URLQueryItem(name: "page_size", value: String(Self.maximumResults)),
            URLQueryItem(name: "page_num", value: "1"),
            URLQueryItem(name: "show_fields", value: "navi"),
        ]
        if around, let origin {
            let gcj02 = ChinaCoordinateTransform.wgs84ToGCJ02(origin)
            items.append(
                URLQueryItem(name: "location",
                             value: String(format: "%.6f,%.6f", gcj02.longitudeDeg, gcj02.latitudeDeg))
            )
            items.append(URLQueryItem(name: "radius", value: String(Self.nearbyRadiusM)))
            items.append(URLQueryItem(name: "sortrule", value: "weight"))
        }
        components.queryItems = items
        guard let url = components.url, url.scheme == "https" else {
            throw AmapDirectError.invalidEndpoint
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw AmapDirectError.invalidResponse
        }
        // A decoder per request keeps the parallel nearby/nationwide searches
        // safe; JSONDecoder is not designed for concurrent use.
        let payload = try JSONDecoder().decode(AmapPlacePayload.self, from: data)
        guard payload.status == "1" else {
            throw AmapDirectError.api(
                code: payload.infocode ?? "UNKNOWN",
                message: payload.info ?? "高德地点搜索失败"
            )
        }
        return transform(payload, origin: origin)
    }

    private func transform(_ payload: AmapPlacePayload, origin: WGS84Point?) -> [PlaceSearchResult] {
        var places: [PlaceSearchResult] = []
        for poi in payload.pois ?? [] {
            let locationText = poi.navi?.entranceLocation.flatMap { $0.isEmpty ? nil : $0 }
                ?? poi.location
            guard let locationText,
                  let gcj02 = Self.parseLocation(locationText)
            else { continue }
            let point = ChinaCoordinateTransform.gcj02ToWGS84(gcj02)
            guard point.isValid else { continue }

            let city = Self.compact(poi.cityName, maximum: 32)
            let district = Self.compact(poi.districtName, maximum: 32)
            places.append(
                PlaceSearchResult(
                    id: Self.compact(poi.id, maximum: 64),
                    name: Self.compact(poi.name, maximum: 96),
                    address: Self.compact(poi.address, maximum: 160),
                    city: city,
                    district: district,
                    displayArea: [city, district].filter { !$0.isEmpty }.joined(separator: " · "),
                    location: point,
                    distanceM: origin.map { Self.distanceM(from: $0, to: point) }
                )
            )
            if places.count >= Self.maximumResults { break }
        }
        return places
    }

    private static func parseLocation(_ value: String) -> GCJ02Point? {
        let parts = value.split(separator: ",")
        guard parts.count == 2,
              let longitude = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let latitude = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              (-180 ... 180).contains(longitude),
              (-90 ... 90).contains(latitude)
        else { return nil }
        return GCJ02Point(longitudeDeg: longitude, latitudeDeg: latitude)
    }

    private static func distanceM(from start: WGS84Point, to end: WGS84Point) -> Double {
        let earthRadiusM = 6_371_000.0
        let startLatitude = start.latitudeDeg * .pi / 180
        let endLatitude = end.latitudeDeg * .pi / 180
        let latitudeDelta = (end.latitudeDeg - start.latitudeDeg) * .pi / 180
        let longitudeDelta = (end.longitudeDeg - start.longitudeDeg) * .pi / 180
        let haversine = pow(sin(latitudeDelta / 2), 2) +
            cos(startLatitude) * cos(endLatitude) * pow(sin(longitudeDelta / 2), 2)
        return (2 * earthRadiusM * asin(sqrt(min(1, max(0, haversine))))).rounded()
    }

    private static func compact(_ value: String?, maximum: Int) -> String {
        let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(maximum))
    }
}

private struct AmapStatusPayload: Decodable {
    let status: String?
    let info: String?
    let infocode: String?
}

private struct AmapPlacePayload: Decodable {
    let status: String?
    let info: String?
    let infocode: String?
    let pois: [Poi]?

    struct Poi: Decodable {
        let id: String?
        let name: String?
        let address: String?
        let cityName: String?
        let districtName: String?
        let location: String?
        let navi: Navi?

        enum CodingKeys: String, CodingKey {
            case id, name, address, location, navi
            case cityName = "cityname"
            case districtName = "adname"
        }
    }

    struct Navi: Decodable {
        let entranceLocation: String?

        enum CodingKeys: String, CodingKey {
            case entranceLocation = "entr_location"
        }
    }
}
