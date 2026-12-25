import Foundation
import MotoNavigationCore

/// Executes platform effects around the authoritative shared C++ NavApp/NavCore.
/// It contains no route matching, maneuver progression, reroute or traffic policy.
@MainActor
final class SharedNavigationRuntime {
    var onSnapshot: ((MotoNavCoreSnapshot) -> Void)?
    var onFailure: ((String) -> Void)?
    /// Latest standalone GNSS fix, available even before NavCore has built a
    /// route view. Phone maps use it to always show the rider arrow.
    var onFix: ((WGS84Point) -> Void)?
    private(set) var latestFix: WGS84Point?

    private let bridge = MotoNavCoreBridge()
    private let locationSource: any NavigationLocationSource
    private let routeProvider: any NavigationRouteProviding
    private var networkTasks: [UInt32: Task<Void, Never>] = [:]
    private var tickTask: Task<Void, Never>?
    private var predictionTask: Task<Void, Never>?
    private var predictionBase: NavigationFix?
    private var predictionDistanceM: Double = 0
    private var lastPredictionAt: Date?
    private var lastAcceptedFixAt: Date?
    /// The demo source already emits 25 Hz fixes; dead reckoning is only for
    /// the roughly 1 Hz stream a real GNSS receiver provides.
    private var highFrequencySource = false
    /// Compass heading of the phone, used instead of GNSS course so the
    /// heading-up map follows the device even while the rider is stopped.
    private var deviceHeadingDeg: Double?
    private var smoothedDeviceHeading: Double?
    private var lastDeviceHeadingAt: TimeInterval = 0
    private var activeRoute: ActiveRoute?
    private var destinationPOIID: String?
    /// Deviation ghost (`GhostRoute 0x2C`): the polyline the rider was supposed
    /// to follow before NavCore rerouted inside the *same* navigation session.
    /// `nil` means "no ghost to draw", and the sender then either omits the
    /// message or sends a clear packet (flags bit0, ghost_token 0,
    /// shared/protocol/ble-navigation-v1.md:604-623).
    private var ghost: Ghost?

    /// The accepted route may change after a reroute. Offline downloads must
    /// follow this geometry instead of the original route-preview candidate.
    var activeRoutePolyline: [GCJ02Point] { activeRoute?.plan.polyline ?? [] }

    /// Pre-deviation route, GCJ-02, thinned to the wire's point ceiling. The
    /// BLE sender only has to split it into <=128-point chunks
    /// (kMaxGhostPointsPerChunk, ble_protocol.hpp:70) with a constant
    /// `ghostToken`; it must not add or reorder points.
    var ghostPolyline: [GCJ02Point]? { ghost?.polyline }
    /// Non-zero replacement token for `ghostPolyline`; every new ghost bumps it so
    /// a late chunk of an older route can never be mixed into the new one
    /// (ble-navigation-v1.md:604, 621-623).
    var ghostToken: UInt32 { ghost?.token ?? 0 }

    /// Speed cameras of the route NavCore actually accepted (`RouteCameras 0x2A`).
    /// Offsets are already absolute along the complete route, so the BLE sender
    /// only truncates to the wire ceiling; switching to a preview candidate must
    /// not leak that candidate's cameras onto the committed route.
    var activeRouteCameras: [RouteCamera] { activeRoute?.plan.cameras ?? [] }

    private struct Ghost {
        let token: UInt32
        let polyline: [GCJ02Point]
    }

    private struct ActiveRoute {
        let plan: RoutePlan
        let origin: WGS84Point
        let destination: WGS84Point
        let destinationPOIID: String?
    }

    /// kMaxGhostPointsTotal (ble_protocol.hpp:71).
    private static let maximumGhostPoints = 6_000

    /// Captures the replaced route and bumps the replacement token. Total points
    /// are capped at `kMaxGhostPointsTotal = 6000` (ble_protocol.hpp:71) here
    /// rather than in the BLE sender, so every consumer of `ghostPolyline`
    /// already holds a sendable list; the sender only chunks it
    /// (<=128 points per chunk, ble_protocol.hpp:70).
    func setGhostRoute(_ polyline: [GCJ02Point]) {
        guard polyline.count >= 2 else {
            clearGhostRoute()
            return
        }
        var nextToken = (ghost?.token ?? 0) &+ 1
        if nextToken == 0 { nextToken = 1 }
        ghost = Ghost(token: nextToken, polyline: Self.decimateGhost(polyline))
    }

    func clearGhostRoute() {
        ghost = nil
    }

    /// Uniform decimation with both endpoints preserved, mirroring
    /// `OpenStreetMapTileDownloader.simplified`: an even stride keeps the route
    /// shape recognisable while bounding the chunk count.
    private static func decimateGhost(_ polyline: [GCJ02Point]) -> [GCJ02Point] {
        guard polyline.count > maximumGhostPoints else { return polyline }
        let step = Double(polyline.count - 1) / Double(maximumGhostPoints - 1)
        var result: [GCJ02Point] = []
        result.reserveCapacity(maximumGhostPoints)
        var position = 0.0
        while result.count < maximumGhostPoints {
            result.append(polyline[min(polyline.count - 1, Int(position.rounded()))])
            position += step
        }
        result[result.count - 1] = polyline[polyline.count - 1]
        return result
    }

    init(
        locationSource: any NavigationLocationSource,
        routeProvider: any NavigationRouteProviding
    ) {
        self.locationSource = locationSource
        self.routeProvider = routeProvider
    }

    @discardableResult
    func start(destination: WGS84Point, destinationPOIID: String? = nil) -> Bool {
        stop()
        self.destinationPOIID = destinationPOIID
        latestFix = nil
        publish(bridge.reset())
        publish(bridge.setNetworkStateName("online"))
        publish(
            bridge.beginNavigation(
                toLongitude: destination.longitudeDeg,
                latitude: destination.latitudeDeg
            )
        )

        do {
            try locationSource.start(
                onFix: { [weak self] fix in self?.accept(fix) },
                onFailure: { [weak self] message in self?.onFailure?(message) }
            )
        } catch {
            onFailure?(error.localizedDescription)
            self.destinationPOIID = nil
            publish(bridge.cancelNavigation())
            return false
        }

        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.publish(self.bridge.tick(atMs: Self.nowMs()))
            }
        }
        return true
    }

    func stop() {
        locationSource.stop()
        tickTask?.cancel()
        tickTask = nil
        predictionTask?.cancel()
        predictionTask = nil
        predictionBase = nil
        lastPredictionAt = nil
        lastAcceptedFixAt = nil
        highFrequencySource = false
        networkTasks.values.forEach { $0.cancel() }
        networkTasks.removeAll()
        activeRoute = nil
        clearGhostRoute()
        destinationPOIID = nil
        latestFix = nil
        publish(bridge.cancelNavigation())
    }

    /// Commits an ESP32 page selection through the same shared NavCore that
    /// produces subsequent BLE snapshots, so the phone cannot switch it back.
    @discardableResult
    func selectDisplayPage(rawValue: UInt8) -> Bool {
        let name: String
        switch rawValue {
        case 0: name = "navigation"
        case 1: name = "speed"
        case 2: name = "compass"
        case 3: name = "music"
        default: return false
        }
        publish(bridge.selectDisplayPageName(name))
        return bridge.snapshot.displayPageName == name
    }

    private func accept(_ fix: NavigationFix) {
        let interval = lastAcceptedFixAt.map {
            fix.timestamp.timeIntervalSince($0)
        } ?? .infinity
        if interval.isFinite {
            if interval < 0.25 {
                highFrequencySource = true
            } else if interval > 0.6 {
                highFrequencySource = false
            }
        }
        lastAcceptedFixAt = fix.timestamp
        predictionBase = fix
        predictionDistanceM = 0
        lastPredictionAt = fix.timestamp
        latestFix = fix.coordinate
        onFix?(fix.coordinate)
        pushFix(fix)
        startPredictionIfNeeded()
    }

    private func pushFix(_ fix: NavigationFix) {
        let commands = bridge.pushFixLongitude(
            fix.coordinate.longitudeDeg,
            latitude: fix.coordinate.latitudeDeg,
            accuracyM: fix.horizontalAccuracyM,
            speedMPS: fix.speedMps ?? 0,
            headingDeg: smoothedDeviceHeading ?? deviceHeadingDeg ?? fix.courseDeg ?? .nan,
            timestampMs: UInt64(max(0, fix.timestamp.timeIntervalSince1970 * 1_000))
        )
        publish(commands)
    }

    /// Real GNSS fixes arrive about once per second, which makes the route,
    /// road network and remaining metres jump several metres at a time. Fill
    /// the gaps with a short dead-reckoning step so the display renders at the
    /// same 5 Hz cadence as the demo. Every real fix resets the prediction.
    private func startPredictionIfNeeded() {
        guard predictionTask == nil else { return }
        predictionTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                let state = self.bridge.snapshot.stateName
                guard state == "navigating" || state == "rerouting",
                      !self.highFrequencySource,
                      let base = self.predictionBase,
                      let speed = base.speedMps, speed >= 2, speed <= 60,
                      let course = base.courseDeg, course.isFinite
                else { continue }
                let now = Date()
                let age = now.timeIntervalSince(base.timestamp)
                guard age > 0.15, age <= 1.4 else { continue }
                let step = min(max(now.timeIntervalSince(
                    self.lastPredictionAt ?? base.timestamp), 0), 0.35)
                guard step > 0.02 else { continue }
                self.predictionDistanceM += speed * step
                self.lastPredictionAt = now
                let coordinate = Self.offset(base.coordinate,
                                             metres: self.predictionDistanceM,
                                             courseDeg: course)
                self.pushFix(NavigationFix(
                    coordinate: coordinate,
                    altitudeM: base.altitudeM,
                    horizontalAccuracyM: max(base.horizontalAccuracyM, 15),
                    speedMps: speed,
                    courseDeg: course,
                    timestamp: now
                ))
            }
            self?.predictionTask = nil
        }
    }

    private static func offset(_ point: WGS84Point, metres: Double,
                               courseDeg: Double) -> WGS84Point {
        let radians = courseDeg * .pi / 180
        let latitude = point.latitudeDeg + (metres * cos(radians)) / 111_195.0
        let longitudeScale = 111_195.0 * max(0.2, cos(point.latitudeDeg * .pi / 180))
        let longitude = point.longitudeDeg + (metres * sin(radians)) / longitudeScale
        return WGS84Point(longitudeDeg: longitude, latitudeDeg: latitude)
    }

    func setDeviceHeading(_ headingDeg: Double?) {
        self.deviceHeadingDeg = headingDeg
        guard let headingDeg, headingDeg.isFinite else { return }
        let state = bridge.snapshot.stateName
        guard state == "navigating" || state == "rerouting" else { return }
        publish(bridge.setDeviceHeadingDeg(filteredDeviceHeading(headingDeg)))
    }

    /// 磁力计航向滤波：手机横在车把上时金属与震动会让罗盘偶尔抖十几度，
    /// 圆屏画面就会「自己转几下又回来」。限制最大转向速率（240°/s）并做
    /// 指数平滑：快速转身仍跟手，抖动与瞬时跳变被吃掉。
    private func filteredDeviceHeading(_ raw: Double) -> Double {
        var value = raw.truncatingRemainder(dividingBy: 360)
        if value < 0 { value += 360 }
        let now = Date().timeIntervalSinceReferenceDate
        guard let previous = smoothedDeviceHeading else {
            smoothedDeviceHeading = value
            lastDeviceHeadingAt = now
            return value
        }
        let dt = min(max(now - lastDeviceHeadingAt, 0.01), 0.25)
        lastDeviceHeadingAt = now
        var delta = value - previous
        while delta > 180 { delta -= 360 }
        while delta < -180 { delta += 360 }
        let maxStep = 240.0 * dt
        if delta > maxStep { delta = maxStep }
        if delta < -maxStep { delta = -maxStep }
        // 12-24：手机横在车把上、人不动时，磁力计的几度抖动若每次都按 0.55
        // 累积，几秒后就会越过设备端驻车门限（9°），让圆屏「自己转一下又复原」。
        // 4° 以内的抖动直接丢弃、不累积；超过 4° 才缓慢跟随，主动转手机仍跟手。
        let magnitude = abs(delta)
        if magnitude <= 4.0 { return previous }
        let gain = magnitude > 30.0 ? 0.80 : 0.35
        var next = (previous + delta * gain).truncatingRemainder(dividingBy: 360)
        if next < 0 { next += 360 }
        smoothedDeviceHeading = next
        return next
    }

    private func publish(_ commands: [MotoNavCoreCommand]) {
        onSnapshot?(bridge.snapshot)
        execute(commands)
    }

    private func execute(_ commands: [MotoNavCoreCommand]) {
        for command in commands {
            guard networkTasks[command.requestID] == nil else { continue }
            switch command.typeName {
            case "request_route":
                let request = RouteRequest(
                    requestID: command.requestID,
                    origin: WGS84Point(
                        longitudeDeg: command.originLongitudeDeg,
                        latitudeDeg: command.originLatitudeDeg
                    ),
                    destination: WGS84Point(
                        longitudeDeg: command.destinationLongitudeDeg,
                        latitudeDeg: command.destinationLatitudeDeg
                    ),
                    isReroute: command.reroute,
                    previousRouteID: bridge.snapshot.routeID.isEmpty
                        ? nil
                        : bridge.snapshot.routeID,
                    destinationPOIID: destinationPOIID
                )
                runRouteRequest(request)

            case "request_traffic":
                // A traffic segment offset is measured from the beginning of
                // the complete route. Refresh with that route's original
                // endpoints, never with the rider's current position.
                guard let activeRoute,
                      activeRoute.plan.routeID == command.routeID
                else {
                    publish(
                        bridge.rejectTrafficRequestID(
                            command.requestID,
                            receivedAtMs: Self.nowMs()
                        )
                    )
                    continue
                }
                let request = RouteRequest(
                    requestID: command.requestID,
                    origin: activeRoute.origin,
                    destination: activeRoute.destination,
                    previousRouteID: activeRoute.plan.routeID,
                    destinationPOIID: activeRoute.destinationPOIID
                )
                runTrafficRequest(request, baseline: activeRoute)

            default:
                continue
            }
        }
    }

    private func runRouteRequest(_ request: RouteRequest) {
        networkTasks[request.requestID] = Task { @MainActor [weak self, routeProvider] in
            defer {
                // Swift 5.7 loses actor isolation inside `defer`.
                Task { @MainActor [weak self] in
                    self?.networkTasks[request.requestID] = nil
                }
            }
            do {
                let envelope = try await routeProvider.route(for: request)
                guard !Task.isCancelled, envelope.requestID == request.requestID else { return }
                guard let self else { return }
                let previousGeneration = self.bridge.snapshot.routeGeneration
                let commands = self.bridge.acceptRoute(
                    Self.bridgeRoute(envelope.route),
                    requestID: request.requestID,
                    receivedAtMs: Self.nowMs()
                )
                if self.bridge.snapshot.routeGeneration != previousGeneration,
                   self.bridge.snapshot.routeID == envelope.route.routeID
                {
                    // Ghost only for a deviation / alternative inside this
                    // navigation session: NavCore marks a reroute, and the
                    // request carries the id of the route it replaces (the same
                    // criteria the providers use, see `previousRouteID` above
                    // and DemoNavigationRouteProvider.route(for:)). A fresh
                    // destination has no meaningful "old route", so it clears.
                    if request.isReroute,
                       request.previousRouteID == self.activeRoute?.plan.routeID,
                       let replaced = self.activeRoute,
                       replaced.plan.routeID != envelope.route.routeID {
                        self.setGhostRoute(replaced.plan.polyline)
                    } else if request.previousRouteID != self.activeRoute?.plan.routeID {
                        self.clearGhostRoute()
                    }
                    self.activeRoute = ActiveRoute(
                        plan: envelope.route,
                        origin: request.origin,
                        destination: request.destination,
                        destinationPOIID: request.destinationPOIID
                    )
                }
                self.publish(commands)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.publish(
                    self?.bridge.rejectRouteRequestID(
                        request.requestID,
                        retryable: true,
                        receivedAtMs: Self.nowMs()
                    ) ?? []
                )
                self?.onFailure?(error.localizedDescription)
            }
        }
    }

    private func runTrafficRequest(_ request: RouteRequest, baseline: ActiveRoute) {
        networkTasks[request.requestID] = Task { @MainActor [weak self, routeProvider] in
            defer {
                // Swift 5.7 loses actor isolation inside `defer`.
                Task { @MainActor [weak self] in
                    self?.networkTasks[request.requestID] = nil
                }
            }
            do {
                let envelope = try await routeProvider.route(for: request)
                guard !Task.isCancelled,
                      envelope.requestID == request.requestID,
                      let self
                else { return }

                // AMap can choose a different route during a refresh. Its
                // traffic offsets are unsafe for the currently displayed route
                // unless the complete GCJ-02 polyline still matches exactly.
                guard self.activeRoute?.plan.routeID == baseline.plan.routeID,
                      TrafficRefreshPolicy.sharesCompleteRouteBaseline(
                          current: baseline.plan,
                          refreshed: envelope.route
                      )
                else {
                    self.publish(
                        self.bridge.rejectTrafficRequestID(
                            request.requestID,
                            receivedAtMs: Self.nowMs()
                        )
                    )
                    return
                }

                let snapshot = self.bridge.snapshot
                let remainingDurationS = TrafficRefreshPolicy.remainingDurationSeconds(
                    refreshedCompleteDurationS: envelope.route.totalDurationS,
                    remainingDistanceM: snapshot.remainingDistanceM,
                    completeDistanceM: snapshot.totalDistanceM
                )
                self.publish(
                    self.bridge.acceptTraffic(
                        forRouteID: baseline.plan.routeID,
                        segments: Self.bridgeTraffic(envelope.route.traffic),
                        remainingDurationS: remainingDurationS,
                        requestID: request.requestID,
                        observedAtMs: Self.nowMs()
                    )
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.publish(
                    self?.bridge.rejectTrafficRequestID(
                        request.requestID,
                        receivedAtMs: Self.nowMs()
                    ) ?? []
                )
            }
        }
    }

    private static func bridgeRoute(_ route: RoutePlan) -> MotoNavRouteValue {
        let value = MotoNavRouteValue()
        value.routeID = route.routeID
        value.totalDistanceM = route.totalDistanceM
        value.totalDurationS = UInt32(clamping: route.totalDurationS)
        value.speedLimitKPH = route.speedLimitKPH ?? 0
        value.generatedAtMs = route.generatedAtMs
        value.polyline = route.polyline.map { point in
            let result = MotoNavPointValue()
            result.longitudeDeg = point.longitudeDeg
            result.latitudeDeg = point.latitudeDeg
            return result
        }
        value.maneuvers = route.maneuvers.map { maneuver in
            let result = MotoNavManeuverValue()
            result.identifier = maneuver.id
            result.typeName = maneuver.type.rawValue
            result.routeOffsetM = maneuver.routeOffsetM
            result.roadName = maneuver.roadName
            result.instructionText = maneuver.instruction
            result.roundaboutExit = UInt8(clamping: maneuver.roundaboutExit)
            return result
        }
        value.traffic = bridgeTraffic(route.traffic)
        return value
    }

    private static func bridgeTraffic(_ traffic: [TrafficSegment]) -> [MotoNavTrafficValue] {
        traffic.map { segment in
            let result = MotoNavTrafficValue()
            result.startOffsetM = segment.startOffsetM
            result.endOffsetM = segment.endOffsetM
            result.levelName = segment.level.rawValue
            return result
        }
    }

    private static func nowMs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1_000)
    }
}
