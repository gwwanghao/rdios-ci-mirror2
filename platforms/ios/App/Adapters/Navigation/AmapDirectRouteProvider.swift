import Foundation
import MotoNavigationCore

enum AmapDirectError: LocalizedError {
    case missingKey
    case invalidEndpoint
    case invalidResponse
    case api(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "请先在设置中填写高德 Web 服务 Key"
        case .invalidEndpoint:
            return "高德服务地址无效"
        case .invalidResponse:
            return "高德服务返回了无法识别的数据"
        case let .api(code, message):
            switch code {
            case "10001", "10003", "10005":
                return "高德 Key 无效或权限不足（\(code)）"
            case "10029":
                return "高德 Key 的日调用额度已用完（\(code)）"
            default:
                break
            }
            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "高德服务暂时不可用（\(code)）" : "\(text)（\(code)）"
        }
    }
}

/// Plans routes directly against AMap's REST API. The app only needs a Web
/// service key; no self-hosted gateway is involved.
final class AmapDirectRouteProvider: NavigationRouteProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var apiKey: String
    private var travelMode: NavigationTravelMode = .driving
    private let session: URLSession
    private let decoder = JSONDecoder()

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func updateKey(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        apiKey = key
    }

    /// Applies to every later route request, including reroutes raised by
    /// NavCore while navigation is already running.
    func updateTravelMode(_ mode: NavigationTravelMode) {
        lock.lock()
        defer { lock.unlock() }
        travelMode = mode
    }

    private var currentKey: String {
        lock.lock()
        defer { lock.unlock() }
        return apiKey
    }

    private var currentMode: NavigationTravelMode {
        lock.lock()
        defer { lock.unlock() }
        return travelMode
    }

    func route(for request: RouteRequest) async throws -> RouteEnvelope {
        let payload = try await fetchRoutePayload(for: request)
        guard let path = payload.route?.paths?.first else {
            throw AmapDirectError.api(code: "NO_ROUTE", message: "高德没有返回可用路线")
        }
        let route = try Self.transform(
            path: path,
            generatedAtMs: UInt64(Date().timeIntervalSince1970 * 1_000)
        )
        return RouteEnvelope(requestID: request.requestID, route: route)
    }

    /// Returns up to three alternatives from one AMap request: strategy 32 for
    /// driving, alternative_route 3 for walking and bicycling.
    func routeOptions(for request: RouteRequest) async throws -> [RoutePlan] {
        let payload = try await fetchRoutePayload(for: request)
        guard let paths = payload.route?.paths, !paths.isEmpty else {
            throw AmapDirectError.api(code: "NO_ROUTE", message: "高德没有返回可用路线")
        }
        let generatedAtMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        var seen = Set<String>()
        var routes: [RoutePlan] = []
        for path in paths.prefix(3) {
            guard let route = try? Self.transform(path: path, generatedAtMs: generatedAtMs),
                  route.polyline.count >= 2,
                  route.totalDistanceM > 0,
                  route.totalDurationS > 0,
                  seen.insert(route.routeID).inserted
            else { continue }
            routes.append(route)
        }
        guard !routes.isEmpty else {
            throw AmapDirectError.api(code: "NO_ROUTE", message: "高德没有返回可用路线")
        }
        return routes
    }

    private func fetchRoutePayload(for request: RouteRequest) async throws -> AmapRoutePayload {
        let key = currentKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AmapDirectError.missingKey }
        let mode = currentMode

        let origin = ChinaCoordinateTransform.wgs84ToGCJ02(request.origin)
        let destination = ChinaCoordinateTransform.wgs84ToGCJ02(request.destination)
        var components = URLComponents(string: "https://restapi.amap.com/v5/direction/\(mode.rawValue)")
        var items = [
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "origin", value: Self.format(origin)),
            URLQueryItem(name: "destination", value: Self.format(destination)),
        ]
        if mode == .driving {
            items.append(URLQueryItem(name: "strategy", value: "32"))
            items.append(URLQueryItem(name: "show_fields", value: "cost,polyline,navi,tmcs"))
        } else {
            // Walking and bicycling have no strategy field and no live traffic;
            // the multi-route knob is alternative_route.
            items.append(URLQueryItem(name: "alternative_route", value: "3"))
            items.append(URLQueryItem(name: "show_fields", value: "cost,polyline,navi"))
        }
        if mode != .bicycling, let poiID = request.destinationPOIID, !poiID.isEmpty {
            items.append(URLQueryItem(name: "destination_id", value: poiID))
        }
        components?.queryItems = items
        guard let url = components?.url, url.scheme == "https" else {
            throw AmapDirectError.invalidEndpoint
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 15
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw AmapDirectError.invalidResponse
        }
        let payload = try decoder.decode(AmapRoutePayload.self, from: data)
        try payload.checkStatus(fallbackMessage: "高德路线规划失败")
        return payload
    }

    private static func format(_ point: GCJ02Point) -> String {
        String(format: "%.6f,%.6f", point.longitudeDeg, point.latitudeDeg)
    }

    // MARK: Response transform

    /// A reported camera further than this from the planned polyline is not the
    /// camera on this route (stale data or a different datum), so it is dropped
    /// instead of being projected onto an arbitrary stretch.
    private static let maximumCameraSnapM = 80.0

    private struct AmapCameraCandidate {
        let camera: AmapRoutePayload.Camera
        let stepStartM: Double
        let stepDistanceM: Double
    }

    private static func transform(
        path: AmapRoutePayload.Path,
        generatedAtMs: UInt64
    ) throws -> RoutePlan {
        let steps = path.steps ?? []
        guard steps.count <= 512 else { throw AmapDirectError.invalidResponse }

        var polyline: [GCJ02Point] = []
        var maneuvers: [RouteManeuver] = []
        var traffic: [TrafficSegment] = []
        var speedLimits: [SpeedLimitSegment] = []
        var cameraCandidates: [AmapCameraCandidate] = []
        var routeOffsetM = 0.0
        var missingStepGeometry = false

        for (index, step) in steps.enumerated() {
            let stepDistanceM = max(0, Double(step.stepDistance ?? "") ?? 0)
            let stepPoints = stepGeometry(step, stepDistanceM: stepDistanceM)
            if stepDistanceM > 0, stepPoints.count < 2 { missingStepGeometry = true }
            appendPolyline(&polyline, stepPoints)

            let action = step.navi?.action ?? ""
            let assistantAction = step.navi?.assistantAction ?? ""
            maneuvers.append(
                RouteManeuver(
                    id: UInt32(index + 1),
                    type: maneuverType(action: action, assistantAction: assistantAction),
                    routeOffsetM: (routeOffsetM + stepDistanceM).rounded(to: 2),
                    roadName: compact(step.roadName, maximum: 96),
                    instruction: compact(step.instruction, maximum: 256),
                    roundaboutExit: roundaboutExit("\(action) \(assistantAction)")
                )
            )

            var tmcOffsetM = routeOffsetM
            for tmc in step.tmcs ?? [] {
                let distanceM = max(0, Double(tmc.distance ?? "") ?? 0)
                let endOffsetM = tmcOffsetM + distanceM
                appendTraffic(
                    &traffic,
                    start: tmcOffsetM,
                    end: endOffsetM,
                    level: trafficLevel(tmc.status ?? "")
                )
                tmcOffsetM = endOffsetM
            }

            // Cameras carry no absolute route offset, so keep the stretch they
            // were reported on and resolve the metres once the final polyline
            // (step geometry or the whole-path fallback) is known.
            for camera in step.cameras ?? [] {
                cameraCandidates.append(
                    AmapCameraCandidate(
                        camera: camera,
                        stepStartM: routeOffsetM,
                        stepDistanceM: stepDistanceM
                    )
                )
            }
            if let limitKPH = step.speedLimit, limitKPH.isFinite,
               limitKPH > 0, limitKPH <= 300 {
                appendSpeedLimit(
                    &speedLimits,
                    start: routeOffsetM,
                    end: routeOffsetM + stepDistanceM,
                    limitKPH: UInt16(clamping: Int(limitKPH.rounded()))
                )
            }
            routeOffsetM += stepDistanceM
        }

        if missingStepGeometry || polyline.count < 2 {
            let complete = parsePolyline(path.polyline ?? "")
            if complete.count >= 2 {
                polyline = complete
            } else if missingStepGeometry {
                throw AmapDirectError.invalidResponse
            }
        }
        guard polyline.count >= 2 else { throw AmapDirectError.invalidResponse }
        guard polyline.count <= 8_192, traffic.count <= 2_048 else {
            throw AmapDirectError.invalidResponse
        }

        let totalDistanceM = max(0, Double(path.distance ?? "") ?? routeOffsetM)
        let stepDurationS = steps.reduce(0.0) { $0 + max(0, Double($1.cost?.duration ?? "") ?? 0) }
        let durationCandidate = Double(path.cost?.duration ?? "") ?? (stepDurationS > 0
            ? stepDurationS
            : Double(path.duration ?? "") ?? 0)
        let totalDurationS = max(0, Int(durationCandidate.rounded()))

        // A whole-path camera block, when a response has it, wins over the
        // per-step ones because those are already merged into `cameraCandidates`.
        var cameras = routeCameras(
            cameraCandidates,
            polyline: polyline,
            totalDistanceM: totalDistanceM
        )
        if cameras.isEmpty, let standalone = path.cameras, !standalone.isEmpty {
            cameras = routeCameras(
                standalone.map { AmapCameraCandidate(camera: $0, stepStartM: 0, stepDistanceM: 0) },
                polyline: polyline,
                totalDistanceM: totalDistanceM
            )
        }
        let orderedLimits = speedLimits.sorted { $0.startOffsetM < $1.startOffsetM }
        // The wire only carries one global limit (ble-navigation-v1.md:256), so
        // pin it to the stretch the rider starts in; the BLE sender advances it
        // through `speedLimitSegments` as `route_progress_m` moves on.
        let globalLimitKPH = orderedLimits.first?.limitKPH

        return RoutePlan(
            routeID: routeIdentifier(path: path, polyline: polyline,
                                     totalDistanceM: totalDistanceM, totalDurationS: totalDurationS),
            provider: "amap",
            coordinateSystem: "GCJ-02",
            generatedAtMs: generatedAtMs,
            totalDistanceM: totalDistanceM.rounded(to: 2),
            totalDurationS: totalDurationS,
            speedLimitKPH: globalLimitKPH,
            polyline: polyline,
            maneuvers: maneuvers,
            traffic: traffic,
            cameras: cameras,
            speedLimitSegments: orderedLimits,
            trafficLightCount: signalCount(path: path)
        )
    }

    /// `RouteLights.lights_ahead` (ble-navigation-v1.md:578) only needs a count,
    /// and that is all AMap publishes: v5 puts `traffic_lights` under `cost`
    /// ("方案中红绿灯个数"), v3 puts it on the path. Positions come from
    /// `RouteTrafficLightProvider` (OpenStreetMap) instead.
    private static func signalCount(path: AmapRoutePayload.Path) -> UInt16? {
        let candidates = [path.cost?.trafficLights, path.trafficLights]
        for candidate in candidates {
            guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let value = Double(text), value.isFinite, value >= 0, value <= 65_535
            else { continue }
            return UInt16(clamping: Int(value.rounded()))
        }
        return nil
    }

    /// Builds the `RouteCameras (0x2A)` list, i.e. the data the firmware needs
    /// for the camera icons and the speed sign (ble-navigation-v1.md:537-566).
    ///
    /// `route_offset_m` must be absolute metres along the whole route, sharing
    /// the datum of `NavigationSnapshot.route_progress_m`
    /// (shared/ble_protocol/include/moto/ble_protocol/ble_protocol.hpp:715-717),
    /// so every camera is snapped onto the GCJ-02 polyline (AMap reports both
    /// the route and the camera in GCJ-02, no conversion needed) and only the
    /// step-relative `distance` is used as a fallback when no position arrives.
    private static func routeCameras(
        _ candidates: [AmapCameraCandidate],
        polyline: [GCJ02Point],
        totalDistanceM: Double
    ) -> [RouteCamera] {
        let vertices = RoutePolylineGeometry.vertices(polyline)
        let cumulative = RoutePolylineGeometry.cumulative(vertices)
        var result: [RouteCamera] = []
        var seen = Set<String>()
        for entry in candidates {
            guard let kind = cameraKind(entry.camera.type) else { continue }
            let limitKPH: UInt16? = entry.camera.limitKPH.flatMap { value in
                guard value.isFinite, value > 0, value <= 255 else { return nil }
                return UInt16(clamping: Int(value.rounded()))
            }
            var offsetM: Double?
            var location: GCJ02Point?
            if let point = entry.camera.point,
               let snapped = RoutePolylineGeometry.nearest(
                   RoutePolylineGeometry.Vertex(
                       latitudeDeg: point.latitudeDeg, longitudeDeg: point.longitudeDeg
                   ),
                   polyline: vertices,
                   cumulative: cumulative
               ), snapped.distanceM <= maximumCameraSnapM {
                offsetM = snapped.offsetM
                location = point
            }
            if offsetM == nil, let distanceM = entry.camera.distanceM, distanceM.isFinite {
                // Some responses only state how far the camera sits inside its
                // step (the exact meaning of `distance` is 待真机验证). Clamp to
                // the step so a misread field cannot teleport the camera into
                // the next stretch.
                guard distanceM >= 0, distanceM <= max(1, entry.stepDistanceM) else { continue }
                let stepRelativeM = entry.stepStartM + distanceM
                offsetM = stepRelativeM
                location = point(at: stepRelativeM, polyline: polyline, cumulative: cumulative)
            }
            guard let metres = offsetM, metres.isFinite,
                  metres >= 0, metres <= max(0, totalDistanceM) + 1,
                  let coordinate = location ?? point(
                      at: metres, polyline: polyline, cumulative: cumulative
                  )
            else { continue }
            let identifier = "\(kind)-\(Int(metres.rounded()))"
            guard seen.insert(identifier).inserted else { continue }
            result.append(RouteCamera(
                kind: kind,
                limitKPH: limitKPH,
                routeOffsetM: metres.rounded(to: 2),
                location: coordinate
            ))
        }
        result.sort { $0.routeOffsetM < $1.routeOffsetM }
        // kMaxRouteCameras = 16 (ble_protocol.hpp:63). Keep the ones closest to
        // the origin: the round display only ever draws the next handful, and a
        // later camera can never be reached without passing these first.
        return Array(result.prefix(16))
    }

    /// Point interpolated along the polyline at an absolute route offset, used
    /// when a camera arrives with a distance but no coordinates.
    private static func point(
        at offsetM: Double,
        polyline: [GCJ02Point],
        cumulative: [Double]
    ) -> GCJ02Point? {
        guard polyline.count >= 2, cumulative.count == polyline.count,
              offsetM.isFinite, offsetM >= 0
        else { return nil }
        for index in 1 ..< polyline.count {
            let start = cumulative[index - 1], end = cumulative[index]
            guard offsetM <= end || index == polyline.count - 1 else { continue }
            let span = end - start
            let ratio = span > 0 ? max(0, min(1, (offsetM - start) / span)) : 0
            let a = polyline[index - 1], b = polyline[index]
            return GCJ02Point(
                longitudeDeg: a.longitudeDeg + (b.longitudeDeg - a.longitudeDeg) * ratio,
                latitudeDeg: a.latitudeDeg + (b.latitudeDeg - a.latitudeDeg) * ratio
            )
        }
        return polyline.last
    }

    /// AMap camera type -> `moto::ble::CameraKind`
    /// (ble_protocol.hpp:702-709). The public v3/v5 route-planning schema does
    /// not document the camera block or a stable type table, so only clearly
    /// identifiable entries are mapped. Anything else returns nil and the camera
    /// is dropped rather than guessed: a wrong kind draws the wrong sign.
    private static func cameraKind(_ raw: String?) -> UInt8? {
        let text = compact(raw, maximum: 64)
        guard !text.isEmpty else { return nil }
        if text.contains("闯红") || text.contains("信号灯") { return 2 }  // RedLight
        if text.contains("区间") { return 3 }                            // Section
        if text.contains("流动") || text.contains("移动") { return 1 }    // Mobile
        if text.contains("测速") || text.contains("限速") { return 0 }    // Fixed
        if text.contains("监控") || text.contains("电子眼") { return 5 }   // Other
        // Numeric codes are unverified against a live response. Historically 0
        // is the plain speed camera; every other number stays unmapped.
        return text == "0" ? 0 : nil
    }

    private static func routeIdentifier(
        path: AmapRoutePayload.Path,
        polyline: [GCJ02Point],
        totalDistanceM: Double,
        totalDurationS: Int
    ) -> String {
        let providerID = compact(path.pathID ?? path.id, maximum: 80)
        if !providerID.isEmpty {
            return compact("amap-\(providerID)", maximum: 96)
        }
        let first = polyline.first ?? GCJ02Point(longitudeDeg: 0, latitudeDeg: 0)
        let last = polyline.last ?? first
        return "amap-\(Int(totalDistanceM.rounded()))-\(totalDurationS)-\(polyline.count)-"
            + String(format: "%.5f-%.5f-%.5f-%.5f",
                     first.longitudeDeg, first.latitudeDeg, last.longitudeDeg, last.latitudeDeg)
    }

    private static func stepGeometry(
        _ step: AmapRoutePayload.Step,
        stepDistanceM: Double
    ) -> [GCJ02Point] {
        let polyline = parsePolyline(step.polyline ?? "")
        if polyline.count >= 2 || stepDistanceM == 0 { return polyline }

        // Some responses omit step geometry but still include it in every TMC.
        // Recover only when coverage is complete; partial fragments would draw
        // a straight line or truncate the route.
        let tmcs = step.tmcs ?? []
        var recovered: [GCJ02Point] = []
        var coveredDistanceM = 0.0
        for tmc in tmcs {
            let distanceM = max(0, Double(tmc.distance ?? "") ?? 0)
            if distanceM == 0 { continue }
            let points = parsePolyline(tmc.polyline ?? "")
            if points.count < 2 { return [] }
            appendPolyline(&recovered, points)
            coveredDistanceM += distanceM
        }
        return coveredDistanceM + 1 >= stepDistanceM ? recovered : []
    }

    private static func parsePolyline(_ value: String) -> [GCJ02Point] {
        guard !value.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var points: [GCJ02Point] = []
        for encoded in value.split(separator: ";") {
            let parts = encoded.split(separator: ",")
            guard parts.count == 2,
                  let longitude = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                  let latitude = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                  longitude.isFinite, latitude.isFinite,
                  (-180 ... 180).contains(longitude),
                  (-90 ... 90).contains(latitude)
            else { return [] }
            points.append(
                GCJ02Point(
                    longitudeDeg: (longitude * 10_000_000).rounded() / 10_000_000,
                    latitudeDeg: (latitude * 10_000_000).rounded() / 10_000_000
                )
            )
        }
        return points
    }

    private static func appendPolyline(_ target: inout [GCJ02Point], _ points: [GCJ02Point]) {
        for point in points where target.last != point {
            target.append(point)
        }
    }

    private static func appendTraffic(
        _ target: inout [TrafficSegment],
        start: Double,
        end: Double,
        level: TrafficLevel
    ) {
        guard end > start else { return }
        let start = start.rounded(to: 2)
        let end = end.rounded(to: 2)
        if let previous = target.last,
           previous.level == level,
           abs(previous.endOffsetM - start) < 0.01
        {
            target[target.count - 1] = TrafficSegment(
                startOffsetM: previous.startOffsetM,
                endOffsetM: end,
                level: level
            )
            return
        }
        target.append(TrafficSegment(startOffsetM: start, endOffsetM: end, level: level))
    }

    /// Same merge rule as `appendTraffic`: consecutive stretches that share a
    /// limit become one segment, so a long motorway does not flood the plan with
    /// identical entries.
    private static func appendSpeedLimit(
        _ target: inout [SpeedLimitSegment],
        start: Double,
        end: Double,
        limitKPH: UInt16
    ) {
        guard end > start else { return }
        let start = start.rounded(to: 2)
        let end = end.rounded(to: 2)
        if let previous = target.last,
           previous.limitKPH == limitKPH,
           abs(previous.endOffsetM - start) < 0.01
        {
            target[target.count - 1] = SpeedLimitSegment(
                startOffsetM: previous.startOffsetM,
                endOffsetM: end,
                limitKPH: limitKPH
            )
            return
        }
        target.append(SpeedLimitSegment(startOffsetM: start, endOffsetM: end, limitKPH: limitKPH))
    }

    private static func maneuverType(action: String, assistantAction: String) -> ManeuverType {
        let primary = compact(action, maximum: 96)
        let assistant = compact(assistantAction, maximum: 96)
        let combined = "\(primary) \(assistant)"

        if combined.contains("到达目的地") || assistant.contains("到达") || assistant.contains("目的地") {
            return .arrive
        }
        if combined.contains("驶出环岛") || combined.contains("离开环岛") || combined.contains("出环岛") {
            return .exit
        }
        if combined.contains("环岛") { return .roundabout }
        if combined.contains("右后方") || combined.contains("右转掉头") || combined.contains("向右掉头") {
            return .uTurnRight
        }
        if combined.contains("左后方") || combined.contains("掉头") { return .uTurnLeft }
        if combined.contains("右前方") || combined.contains("稍向右") || combined.contains("靠右") {
            return .slightRight
        }
        if combined.contains("左前方") || combined.contains("稍向左") || combined.contains("靠左") {
            return .slightLeft
        }
        if combined.contains("急向右") || combined.contains("大幅右转") { return .sharpRight }
        if combined.contains("急向左") || combined.contains("大幅左转") { return .sharpLeft }
        if combined.contains("右转") { return .right }
        if combined.contains("左转") { return .left }
        if combined.contains("直行") || combined.contains("沿") ||
            combined.contains("前行") || combined.contains("继续")
        {
            return .continue
        }
        return .unknown
    }

    private static func trafficLevel(_ status: String) -> TrafficLevel {
        let value = compact(status, maximum: 32).lowercased()
        if value.contains("严重拥堵") || value == "blocked" || value == "severe" {
            return .severe
        }
        if value.contains("拥堵") || value == "congested" { return .congested }
        if value.contains("缓行") || value == "slow" { return .slow }
        if value.contains("畅通") || value == "smooth" || value == "free" { return .freeFlow }
        return .unknown
    }

    private static func roundaboutExit(_ text: String) -> Int {
        guard let range = text.range(of: "第\\s*(\\d{1,2})\\s*个?出口", options: .regularExpression)
        else { return 0 }
        let digits = text[range].filter(\.isNumber)
        return min(32, Int(digits).map { max(0, $0) } ?? 0)
    }

    private static func compact(_ value: String?, maximum: Int) -> String {
        let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(maximum))
    }
}

private extension Double {
    func rounded(to digits: Int) -> Double {
        let scale = Foundation.pow(10, Double(digits))
        return (self * scale).rounded() / scale
    }
}

// MARK: - AMap payload

/// Lenient scalar reads for the undocumented / inconsistently typed AMap fields.
/// The web service mixes JSON numbers and numeric strings (and occasionally
/// booleans), and none of the newly parsed camera / speed-limit members are
/// covered by the public v3/v5 schema, so a type surprise must degrade to "no
/// data" rather than throw away an otherwise valid route.
enum AmapLoose {
    static func firstText<K: CodingKey>(
        _ keys: [K],
        in container: KeyedDecodingContainer<K>
    ) -> String? {
        for key in keys {
            if let text = (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
                continue
            }
            if let number = (try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil {
                guard number.isFinite else { continue }
                return number == number.rounded() && abs(number) < 1e15
                    ? String(Int(number))
                    : String(number)
            }
            if let flag = (try? container.decodeIfPresent(Bool.self, forKey: key)) ?? nil {
                return flag ? "1" : "0"
            }
        }
        return nil
    }

    static func firstNumber<K: CodingKey>(
        _ keys: [K],
        in container: KeyedDecodingContainer<K>
    ) -> Double? {
        for key in keys {
            if let number = (try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil {
                if number.isFinite { return number }
                continue
            }
            if let text = (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil,
               let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               value.isFinite {
                return value
            }
            if let flag = (try? container.decodeIfPresent(Bool.self, forKey: key)) ?? nil {
                return flag ? 1 : 0
            }
        }
        return nil
    }
}

struct AmapRoutePayload: Decodable {
    let status: String?
    let info: String?
    let infocode: String?
    let route: Route?

    struct Route: Decodable {
        let paths: [Path]?
    }

    struct Path: Decodable {
        let distance: String?
        let duration: String?
        let polyline: String?
        let steps: [Step]?
        let cost: Cost?
        let pathID: String?
        let id: String?
        /// 限行标记，"0"/"1"：v5 文档明确它只表示是否规避了限行，不是限速，
        /// 因此绝不参与 speedLimitKPH 的计算，只是保留解析入口。
        let restriction: String?
        /// 红绿灯个数（v3 直接挂在 path 上；v5 挪到了 cost 里）。
        let trafficLights: String?
        /// 整条路线级别的电子眼（少数响应形态），仅在 steps 里没有时兜底。
        let cameras: [Camera]?

        enum CodingKeys: String, CodingKey {
            case distance, duration, polyline, steps, cost, id, restriction, cameras
            case pathID = "path_id"
            case trafficLights = "traffic_lights"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            distance = try container.decodeIfPresent(String.self, forKey: .distance)
            duration = try container.decodeIfPresent(String.self, forKey: .duration)
            polyline = try container.decodeIfPresent(String.self, forKey: .polyline)
            steps = try container.decodeIfPresent([Step].self, forKey: .steps)
            cost = try container.decodeIfPresent(Cost.self, forKey: .cost)
            pathID = try container.decodeIfPresent(String.self, forKey: .pathID)
            id = try container.decodeIfPresent(String.self, forKey: .id)
            // The three extras below are only partly documented, so a wrong
            // JSON scalar type must degrade to "no data" instead of throwing the
            // whole route response away.
            restriction = AmapLoose.firstText([.restriction], in: container)
            trafficLights = AmapLoose.firstText([.trafficLights], in: container)
            cameras = (try? container.decodeIfPresent([Camera].self, forKey: .cameras)) ?? nil
        }
    }

    struct Step: Decodable {
        let instruction: String?
        let roadName: String?
        let stepDistance: String?
        let polyline: String?
        let cost: Cost?
        let navi: Navi?
        let tmcs: [Tmc]?
        /// 分段电子眼。高德公开文档（v3/v5 路径规划）里没有列出该字段，
        /// 字段名与类型码表都待真机验证；缺失时只是拿不到摄像头。
        let cameras: [Camera]?
        /// 分段限速 km/h。同样待真机验证：v3/v5 文档都没有输出道路限速字段。
        let speedLimit: Double?

        enum CodingKeys: String, CodingKey {
            case instruction, polyline, cost, navi, tmcs, cameras
            case roadName = "road_name"
            case stepDistance = "step_distance"
            case speedLimit = "speed_limit"
            case speedLimitAlt = "limit"
            case maxSpeed = "max_speed"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            instruction = try container.decodeIfPresent(String.self, forKey: .instruction)
            roadName = try container.decodeIfPresent(String.self, forKey: .roadName)
            stepDistance = try container.decodeIfPresent(String.self, forKey: .stepDistance)
            polyline = try container.decodeIfPresent(String.self, forKey: .polyline)
            cost = try container.decodeIfPresent(Cost.self, forKey: .cost)
            navi = try container.decodeIfPresent(Navi.self, forKey: .navi)
            tmcs = try container.decodeIfPresent([Tmc].self, forKey: .tmcs)
            // An undocumented shape (for example an object instead of an array)
            // must not fail the whole route, so the list is decoded leniently.
            cameras = (try? container.decodeIfPresent([Camera].self, forKey: .cameras)) ?? nil
            speedLimit = AmapLoose.firstNumber(
                [.speedLimit, .speedLimitAlt, .maxSpeed],
                in: container
            )
        }
    }

    /// 一个电子眼。高德没有公开 v3/v5 的 camera 结构，所以每个键都写了常见
    /// 别名，且全部按「解析不到就丢弃这一条」处理：字符串和数字混用也能读。
    struct Camera: Decodable {
        /// 类型（数字码或中文文案），映射见 `AmapDirectRouteProvider.cameraKind`。
        let type: String?
        /// 距所在 step 起点的米数。
        let distanceM: Double?
        /// 摄像头坐标，高德输出 GCJ-02，与 polyline 同基准。
        let point: GCJ02Point?
        /// 该摄像头关联的限速 km/h。
        let limitKPH: Double?

        enum CodingKeys: String, CodingKey {
            case type, distance, position, coordinate, location
            case longitude, latitude, lng, lon, x, y
            case limit, speed, speedLimit = "speed_limit", limitSpeed = "limit_speed"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = AmapLoose.firstText([.type], in: container)
            distanceM = AmapLoose.firstNumber([.distance], in: container)
            limitKPH = AmapLoose.firstNumber([.limit, .speed, .speedLimit, .limitSpeed],
                                             in: container)
            // Either a "lng,lat" string or split longitude/latitude members.
            var longitude = AmapLoose.firstNumber([.longitude, .lng, .lon, .x], in: container)
            var latitude = AmapLoose.firstNumber([.latitude, .y], in: container)
            if longitude == nil || latitude == nil {
                let pair = AmapLoose.firstText([.position, .coordinate, .location],
                                               in: container) ?? ""
                let parts = pair.split(separator: ",").compactMap {
                    Double($0.trimmingCharacters(in: .whitespaces))
                }
                if parts.count == 2 {
                    longitude = longitude ?? parts[0]
                    latitude = latitude ?? parts[1]
                }
            }
            if let longitude = longitude, let latitude = latitude,
               (-180 ... 180).contains(longitude), (-90 ... 90).contains(latitude) {
                point = GCJ02Point(
                    longitudeDeg: (longitude * 10_000_000).rounded() / 10_000_000,
                    latitudeDeg: (latitude * 10_000_000).rounded() / 10_000_000
                )
            } else {
                point = nil
            }
        }
    }

    struct Navi: Decodable {
        let action: String?
        let assistantAction: String?

        enum CodingKeys: String, CodingKey {
            case action
            case assistantAction = "assistant_action"
        }
    }

    struct Cost: Decodable {
        let duration: String?
        /// v5 的 `show_fields=cost` 输出「方案中红绿灯个数」。
        let trafficLights: String?

        enum CodingKeys: String, CodingKey {
            case duration
            case trafficLights = "traffic_lights"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            duration = try container.decodeIfPresent(String.self, forKey: .duration)
            // Some responses publish the count as a JSON number.
            trafficLights = AmapLoose.firstText([.trafficLights], in: container)
        }
    }

    struct Tmc: Decodable {
        let distance: String?
        let status: String?
        let polyline: String?

        enum CodingKeys: String, CodingKey {
            case distance, status, polyline
            case distanceAlt = "tmc_distance"
            case statusAlt = "tmc_status"
            case polylineAlt = "tmc_polyline"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let primaryDistance = try container.decodeIfPresent(String.self, forKey: .distance)
            let alternateDistance = try container.decodeIfPresent(String.self, forKey: .distanceAlt)
            distance = primaryDistance ?? alternateDistance

            let primaryStatus = try container.decodeIfPresent(String.self, forKey: .status)
            let alternateStatus = try container.decodeIfPresent(String.self, forKey: .statusAlt)
            status = primaryStatus ?? alternateStatus

            let primaryPolyline = try container.decodeIfPresent(String.self, forKey: .polyline)
            let alternatePolyline = try container.decodeIfPresent(String.self, forKey: .polylineAlt)
            polyline = primaryPolyline ?? alternatePolyline
        }
    }

    func checkStatus(fallbackMessage: String) throws {
        guard status == "1" else {
            throw AmapDirectError.api(
                code: infocode ?? "UNKNOWN",
                message: info ?? fallbackMessage
            )
        }
    }
}
