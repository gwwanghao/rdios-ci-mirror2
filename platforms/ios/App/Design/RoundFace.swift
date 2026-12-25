import MotoNavigationCore
import SwiftUI
import UIKit

/// What the handlebar display is showing, reduced to the values the phone can
/// mirror faithfully. Used as the 3D model's screen texture and as the flat
/// mirror during a ride. Geometry is authored directly on the 466 px round
/// canvas of the 3.0「经典」design sheet (centre 233,233, heading-up), with the
/// rider anchored at design (233, 308).
struct RoundFace: Equatable {
    enum Lifecycle: Equatable {
        case phoneOffline, connecting, connected, ready, planning
        var title: String {
            switch self {
            case .phoneOffline: return "Waiting for phone"
            case .connecting: return "Connecting"
            case .connected: return "Connected"
            case .ready: return "Ready to ride"
            case .planning: return "Building route"
            }
        }

        var subtitle: String {
            switch self {
            case .phoneOffline: return "请打开手机应用"
            case .connecting: return "正在建立连接"
            case .connected: return "连接成功"
            case .ready: return "请在手机选择目的地"
            case .planning: return "正在规划路线"
            }
        }
    }

    enum RideStatus: Equatable { case navigating, rerouting, offline, arrived }

    enum RideSignal: Equatable {
        case none, red, green, yellow
    }

    struct Ride: Equatable {
        var status: RideStatus
        var maneuverSymbol: String?
        var distanceValue: String
        var distanceUnit: String
        /// 0…1000, quantised so texture updates stay rare.
        var progressPermille: Int
        /// Route window in canvas pixels.
        var route: [CGPoint]
        var traffic: String
        var speedLimitKPH: Int = 0
        /// Current speed in km/h, from the phone's location updates.
        var speedKPH: Int = 0
        /// Remaining ride time in seconds, shown as hours:minutes.
        var remainingDurationS: Int = 0
        /// Remaining ride distance in metres, from the shared core.
        var remainingDistanceM: Double = 0
        /// Whole-route length in metres, shown by the trip capsule.
        var totalDistanceM: Double = 0
        /// Current road name for the bottom label.
        var roadName: String = ""
        /// LaneTurn raw values (1 left, 3 straight, 5 right).
        var lanes: [Int] = []
        var recommendedLane: Int = -1
        /// Per-lane "drivable" flags mirroring the design's lit lane cells.
        /// Empty falls back to highlighting `recommendedLane`.
        var laneLit: [Bool] = []
        var signal: RideSignal = .none
        var signalCountdown: Int = 0
        /// Average-speed enforcement zone (in_zone). The zone card only shows
        /// while this is true.
        var zoneActive: Bool = false
        var zoneAverageKPH: Int = 0
        var zoneLimitKPH: Int = 0
        /// zone_progress, 0…1000.
        var zoneProgressPermille: Int = 0
        /// Fused map/IMU heading, used by the compass beside the traffic light.
        var headingDeg: Double = 0
        /// Real OSM geometry projected into canvas coordinates, so the map
        /// underlay can show the actual street network.
        var mapRoads: [RoundFaceMapRoad] = []
        var mapBuildings: [RoundFaceMapBuilding] = []
        /// Demo mirror only: 0…3 selects the four finalized design screens
        /// (S1 巡航直行 / S2 右转提示 / S3 红灯读秒 / S4 超速告警). -1 = live data.
        var demoState: Int = -1
    }

    enum Content: Equatable {
        case lifecycle(Lifecycle)
        case ride(Ride)
    }

    var content: Content

    /// 圆屏导航主题：只剩墨黑（0），与固件连线的 style 数值一致；线值 17 已归一为 0。
    var theme: FaceTheme = .ink

    /// 进度弧的手机端主题设置（方位 / 粗细 / 边距 / 端点圆点）。
    /// 12-24：预览必须和固件一致，固件的弧中心线半径、方位、线宽、圆点全部来自
    /// 「主题设置」，这里原样带进来。声明必须放在 theme 之后，memberwise init 才
    /// 允许 `RoundFace(content:theme:arc:)` 的调用顺序。
    var arc: ArcStyle = ArcStyle()

    struct ArcStyle: Equatable {
        var position = 0        // 0 默认 / 1 上 / 2 下 / 3 左 / 4 右
        var linePx: CGFloat = 5 // 弧身粗细（固件默认 5）
        var borderPx: CGFloat = 0
        var marginPx: CGFloat = 0
        var dotPx: CGFloat = 10 // 端点圆点直径（固件默认 10）
        var solidHex = 0xF1E7D6
        var borderHex = 0xFFFFFF
        var dotHex = 0          // 0 = 跟随弧身色
    }

    static let canvas: CGFloat = 466
    /// Rider anchor: the current-position dart rides the route start
    /// (设计稿 y=308) on the classic sheets.
    static func vehicle(_ theme: FaceTheme) -> CGPoint {
        CGPoint(x: 233, y: theme.usesStreetLayout ? 318 : 308)
    }
    static let pixelsPerMeter: Double = 0.44 * 466 / 360
}

struct RoundFaceMapRoad: Equatable {
    let kind: String
    let name: String
    let points: [CGPoint]
}

struct RoundFaceMapBuilding: Equatable {
    let points: [CGPoint]
    var buildingClass: String = "generic"
}

// MARK: - Deriving the face from app state

extension RoundFace {
    @MainActor
    static func current(for model: AppModel, overview: Bool = false) -> RoundFace {
        let theme = FaceTheme(rawValue: model.displayTheme) ?? .ink
        let arc = arcStyle(for: model, theme: theme)
        if model.isNavigationActive {
            let snapshot = model.navigation
            switch snapshot.stateName {
            case "navigating", "rerouting", "arrived":
                let riderOrigin = Self.riderOrigin(snapshot)
                var ride = ride(
                    from: snapshot,
                    theme: theme,
                    fallbackRoadName: riderOrigin.flatMap {
                        model.surroundingMap.nearestRoadName(around: $0)
                    },
                    overview: overview
                )
                if model.isDemoActive {
                    applyDemoGuidance(to: &ride, snapshot: snapshot, theme: theme)
                    applyDemoZone(to: &ride, model: model)
                }
                let scene = model.surroundingMap.currentScene
                if let scene {
                    ride.mapRoads = projectedRoads(scene, snapshot: snapshot,
                                                   overview: overview,
                                                   anchor: vehicle(theme))
                    ride.mapBuildings = projectedBuildings(scene, snapshot: snapshot,
                                                           overview: overview,
                                                           anchor: vehicle(theme))
                }
                return RoundFace(content: .ride(ride), theme: theme, arc: arc)
            default:
                return RoundFace(content: .lifecycle(.planning), theme: theme, arc: arc)
            }
        }
        switch model.device.connection {
        case .connected:
            return RoundFace(content: .lifecycle(model.deviceReady ? .ready : .connected),
                             theme: theme, arc: arc)
        case .connecting:
            return RoundFace(content: .lifecycle(.connecting), theme: theme, arc: arc)
        case .idle, .scanning, .failed, .bluetoothUnavailable:
            return RoundFace(content: .lifecycle(.phoneOffline), theme: theme, arc: arc)
        }
    }

    /// 把手机端「主题设置 → 进度弧」原样搬进预览；没设置过的项跟随固件默认。
    @MainActor
    static func arcStyle(for model: AppModel, theme: FaceTheme) -> ArcStyle {
        var arc = ArcStyle()
        guard let values = model.themeStyleOptions[theme.rawValue] else { return arc }
        arc.position = values.progressArcPos
        if values.progressArcPx > 0 { arc.linePx = CGFloat(values.progressArcPx) }
        if values.progressBorderPx > 0 { arc.borderPx = CGFloat(values.progressBorderPx) }
        arc.marginPx = CGFloat(values.arcMarginPx)
        if values.arcDotPx > 0 { arc.dotPx = CGFloat(values.arcDotPx) }
        if values.progressArc != 0 { arc.solidHex = values.progressArc }
        if values.progressBorder != 0 { arc.borderHex = values.progressBorder }
        arc.dotHex = values.arcDotColor
        return arc
    }

    private static func ride(from snapshot: MotoNavCoreSnapshot,
                             theme: FaceTheme,
                             fallbackRoadName: String? = nil,
                             overview: Bool = false) -> Ride {
        let status: RideStatus
        switch snapshot.stateName {
        case "rerouting": status = .rerouting
        case "arrived": status = .arrived
        default: status = snapshot.networkName == "offline" ? .offline : .navigating
        }

        var symbol: String?
        var value = ""
        var unit = ""
        if status == .arrived {
            symbol = "flag.checkered"
        } else if snapshot.hasNextManeuver {
            symbol = maneuverSymbol(snapshot.maneuverTypeName)
            let meters = max(0, snapshot.distanceToManeuverM)
            if meters >= 1_000 {
                value = String(format: "%.1f", meters / 1_000)
                unit = "km"
            } else {
                value = "\(Int((meters / 5).rounded()) * 5)"
                unit = "m"
            }
        }

        let progress = snapshot.totalDistanceM > 0
            ? min(1, max(0, snapshot.routeProgressM / snapshot.totalDistanceM))
            : 0

        return Ride(
            status: status,
            maneuverSymbol: symbol,
            distanceValue: value,
            distanceUnit: unit,
            progressPermille: Int((progress * 1_000).rounded()),
            route: projectedRoute(snapshot, overview: overview, anchor: vehicle(theme)),
            traffic: snapshot.trafficName,
            speedLimitKPH: Int(snapshot.speedLimitKPH),
            speedKPH: Int((snapshot.speedMPS * 3.6).rounded()),
            remainingDurationS: Int(snapshot.remainingDurationS),
            remainingDistanceM: max(0, snapshot.remainingDistanceM),
            totalDistanceM: max(0, snapshot.totalDistanceM),
            roadName: snapshot.roadName.isEmpty
                ? (fallbackRoadName ?? "")
                : snapshot.roadName,
            headingDeg: snapshot.headingDeg.isFinite ? snapshot.headingDeg : 0
        )
    }

    /// The rider's current GCJ-02 fix carried by the route view. Projecting the
    /// cached road network around this live origin keeps the round map moving
    /// every navigation tick instead of stepping once per map-scene refresh.
    private static func riderOrigin(_ snapshot: MotoNavCoreSnapshot) -> OfflineMapPointE6? {
        guard snapshot.hasRouteView else { return nil }
        let latitude = snapshot.routeViewOriginLatitudeDeg
        let longitude = snapshot.routeViewOriginLongitudeDeg
        guard latitude.isFinite, longitude.isFinite,
              (-85.0 ... 85.0).contains(latitude), (-180.0 ... 180.0).contains(longitude),
              abs(latitude) > 0.000_1, abs(longitude) > 0.000_1
        else { return nil }
        return OfflineMapPointE6(latitudeE6: Int32((latitude * 1_000_000).rounded()),
                                 longitudeE6: Int32((longitude * 1_000_000).rounded()))
    }

    /// Demo mirror: cycles the four finalized design screens of the classic
    /// sheet (S1 巡航直行 → S2 右转提示 → S3 红灯读秒 → S4 超速告警), 8 s each,
    /// so the in-app face matches `previews/s1.png … s4.png` one to one. The
    /// simulated ride / BLE demo data flow below this layer is untouched.
    private static func applyDemoGuidance(
        to ride: inout Ride,
        snapshot: MotoNavCoreSnapshot,
        theme: FaceTheme
    ) {
        guard ride.status == .navigating || ride.status == .rerouting else { return }
        let now = snapshot.nowMs
        let state = Int(now / 8_000) % 4
        ride.demoState = state
        ride.lanes = [1, 3, 3, 3, 5]
        ride.laneLit = [false, true, true, true, false]
        ride.zoneActive = true
        if theme.usesStreetLayout {
            // 街景设计稿四态：左转接近 → 直行巡航 → 红灯读秒 → 超速告警。
            switch state {
            case 0:
                ride.lanes = [1, 3, 3, 3, 5]
                ride.laneLit = [true, false, false, false, false]
                ride.maneuverSymbol = "arrow.turn.up.left"
                ride.distanceValue = "19"
                ride.distanceUnit = "m"
                ride.speedKPH = 0
                ride.speedLimitKPH = 60
                ride.signal = .green
                ride.signalCountdown = 0
                ride.progressPermille = 180
            case 1:
                ride.lanes = [1, 3, 3, 3, 5]
                ride.laneLit = [false, true, true, true, false]
                ride.maneuverSymbol = "arrow.up"
                ride.distanceValue = "300"
                ride.distanceUnit = "m"
                ride.speedKPH = 45
                ride.speedLimitKPH = 60
                ride.signal = .green
                ride.signalCountdown = 0
                ride.progressPermille = 620
            case 2:
                ride.lanes = [1, 3, 5]
                ride.laneLit = [false, false, true]
                ride.maneuverSymbol = "arrow.turn.up.right"
                ride.distanceValue = "80"
                ride.distanceUnit = "m"
                ride.speedKPH = 0
                ride.speedLimitKPH = 60
                ride.signal = .red
                ride.signalCountdown = 23
                ride.progressPermille = 760
            default:
                ride.lanes = [3, 3, 5, 5]
                ride.laneLit = [false, true, false, false]
                ride.maneuverSymbol = "arrow.turn.up.right"
                ride.distanceValue = "120"
                ride.distanceUnit = "m"
                ride.speedKPH = 68
                ride.speedLimitKPH = 60
                ride.signal = .none
                ride.signalCountdown = 0
                ride.progressPermille = 880
            }
            return
        }
        switch state {
        case 0: // S1 巡航直行 · 800 m · 45/60 · arc 234°
            ride.maneuverSymbol = "arrow.up"
            ride.distanceValue = "800"
            ride.distanceUnit = "m"
            ride.speedKPH = 45
            ride.speedLimitKPH = 60
            ride.signal = .none
            ride.signalCountdown = 0
            ride.zoneAverageKPH = 58
            ride.zoneLimitKPH = 60
            ride.zoneProgressPermille = 620
            ride.progressPermille = 975
        case 1: // S2 右转提示 · 300 m · 45/60 · arc 236°
            ride.maneuverSymbol = "arrow.turn.up.right"
            ride.distanceValue = "300"
            ride.distanceUnit = "m"
            ride.speedKPH = 45
            ride.speedLimitKPH = 60
            ride.signal = .none
            ride.signalCountdown = 0
            ride.zoneAverageKPH = 58
            ride.zoneLimitKPH = 60
            ride.zoneProgressPermille = 620
            ride.progressPermille = 983
        case 2: // S3 红灯读秒 · 526 m · 30/40 · disc counts 23 s down · arc 229°
            ride.maneuverSymbol = "arrow.up"
            ride.distanceValue = "526"
            ride.distanceUnit = "m"
            ride.speedKPH = 30
            ride.speedLimitKPH = 40
            ride.signal = .red
            ride.signalCountdown = max(1, 23 - Int((now % 8_000) / 1_000))
            ride.zoneAverageKPH = 58
            ride.zoneLimitKPH = 60
            ride.zoneProgressPermille = 620
            ride.progressPermille = 954
        default: // S4 超速告警 · 300 m · 68/60 red face · zone 62/60 all red · arc 240°
            ride.maneuverSymbol = "arrow.turn.up.right"
            ride.distanceValue = "300"
            ride.distanceUnit = "m"
            ride.speedKPH = 68
            ride.speedLimitKPH = 60
            ride.signal = .none
            ride.signalCountdown = 0
            ride.zoneAverageKPH = 62
            ride.zoneLimitKPH = 60
            ride.zoneProgressPermille = 800
            ride.progressPermille = 1_000
        }
    }

    /// Overrides the demo's built-in average-speed zone with the values the
    /// rider set on the demo navigation screen. Averaging still comes from the
    /// demo states, so lowering the limit visibly turns the card red.
    @MainActor
    private static func applyDemoZone(to ride: inout Ride, model: AppModel) {
        ride.zoneActive = model.demoZoneEnabled
        guard model.demoZoneEnabled else { return }
        ride.zoneLimitKPH = Int(model.demoZoneLimitKPH.rounded())
        let total = max(1, model.demoZoneDistanceM)
        let remaining = min(max(0, model.demoZoneRemainingM), total)
        ride.zoneProgressPermille = Int(((total - remaining) / total * 1_000).rounded())
    }

    private static func projectedRoute(_ snapshot: MotoNavCoreSnapshot,
                                       overview: Bool,
                                       anchor: CGPoint) -> [CGPoint] {
        guard snapshot.hasRouteView, snapshot.routeViewPoints.count >= 2 else { return [] }
        let originLatitude = snapshot.routeViewOriginLatitudeDeg
        let originLongitude = snapshot.routeViewOriginLongitudeDeg
        let metersPerDegree = Double.pi / 180 * 6_378_137.0
        let ppm = pixelsPerMeter * (overview ? 0.55 : 1)
        let longitudeScale = cos(originLatitude * .pi / 180) * metersPerDegree * ppm
        let latitudeScale = metersPerDegree * ppm
        let heading = (snapshot.headingDeg.isFinite ? snapshot.headingDeg : 0) * .pi / 180
        let sinHeading = sin(heading)
        let cosHeading = cos(heading)
        return snapshot.routeViewPoints.map { point in
            let east = (point.longitudeDeg - originLongitude) * longitudeScale
            let north = (point.latitudeDeg - originLatitude) * latitudeScale
            let right = east * cosHeading - north * sinHeading
            let forward = east * sinHeading + north * cosHeading
            // Whole pixels keep the face Equatable-stable between tiny GPS updates.
            return CGPoint(
                x: (anchor.x + right).rounded(),
                y: (anchor.y - forward).rounded()
            )
        }
    }

    private static func projectedRoads(
        _ scene: OfflineMapSceneWindow,
        snapshot: MotoNavCoreSnapshot,
        overview: Bool,
        anchor: CGPoint
    ) -> [RoundFaceMapRoad] {
        let project = sceneProjector(scene, snapshot: snapshot, overview: overview,
                                     anchor: anchor)
        return scene.roads.map { road in
            RoundFaceMapRoad(kind: road.roadClass,
                             name: road.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                             points: road.points.map(project))
        }
    }

    private static func projectedBuildings(
        _ scene: OfflineMapSceneWindow,
        snapshot: MotoNavCoreSnapshot,
        overview: Bool,
        anchor: CGPoint
    ) -> [RoundFaceMapBuilding] {
        let project = sceneProjector(scene, snapshot: snapshot, overview: overview,
                                     anchor: anchor)
        return scene.buildings.map { building in
            RoundFaceMapBuilding(points: building.points.map(project),
                                 buildingClass: building.buildingClass)
        }
    }

    private static func sceneProjector(
        _ scene: OfflineMapSceneWindow,
        snapshot: MotoNavCoreSnapshot,
        overview: Bool,
        anchor: CGPoint
    ) -> (OfflineMapPointE6) -> CGPoint {
        // The scene window is only refreshed when the rider has moved far
        // enough to need new coverage. Re-anchor it on the live fix so the
        // street network scrolls with each 5 Hz navigation snapshot.
        let fix = riderOrigin(snapshot) ?? scene.origin
        let originLatitude = Double(fix.latitudeE6) / 1_000_000
        let originLongitude = Double(fix.longitudeE6) / 1_000_000
        let metersPerDegree = Double.pi / 180 * 6_378_137.0
        let ppm = pixelsPerMeter * (overview ? 0.55 : 1)
        let longitudeScale = cos(originLatitude * .pi / 180) * metersPerDegree * ppm
        let latitudeScale = metersPerDegree * ppm
        let heading = (snapshot.headingDeg.isFinite ? snapshot.headingDeg : 0) * .pi / 180
        let sinHeading = sin(heading)
        let cosHeading = cos(heading)
        return { point in
            let east = (Double(point.longitudeE6) / 1_000_000 - originLongitude) * longitudeScale
            let north = (Double(point.latitudeE6) / 1_000_000 - originLatitude) * latitudeScale
            let right = east * cosHeading - north * sinHeading
            let forward = east * sinHeading + north * cosHeading
            return CGPoint(
                x: (anchor.x + right).rounded(),
                y: (anchor.y - forward).rounded()
            )
        }
    }

    static func maneuverSymbol(_ typeName: String) -> String {
        switch ManeuverType(rawValue: typeName) ?? .unknown {
        case .slightLeft: return "arrow.up.left"
        case .left: return "arrow.turn.up.left"
        case .sharpLeft: return "arrow.turn.down.left"
        case .uTurnLeft: return "arrow.uturn.down"
        case .slightRight: return "arrow.up.right"
        case .right: return "arrow.turn.up.right"
        case .sharpRight: return "arrow.turn.down.right"
        case .uTurnRight: return "arrow.uturn.down"
        case .roundabout: return "arrow.triangle.turn.up.right.circle"
        case .exit: return "arrow.up.right"
        case .arrive: return "flag.checkered"
        case .continue, .unknown: return "arrow.up"
        }
    }
}

// MARK: - Drawing

/// The display drawn on a fixed 466 × 466 canvas, then scaled to fit.
struct RoundFaceView: View {
    let face: RoundFace
    /// When true the caller draws a real map behind this view; the canvas keeps
    /// only guidance overlays (arrow, distance, lanes, signals, speed).
    var realMap: Bool = false
    /// 地图显示开关（来自手机设置页，与固件同步）。
    var buildingsVisible: Bool = true
    var mapMinimal: Bool = false

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            Group {
                if face.theme == .motoNav, case let .ride(ride) = face.content {
                    MotoNavFaceCanvas(ride: ride,
                                      buildingsVisible: buildingsVisible,
                                      mapMinimal: mapMinimal)
                } else {
                    RoundFaceCanvas(face: face, realMap: realMap)
                }
            }
            .scaleEffect(side / RoundFace.canvas, anchor: .center)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(Circle())
        .environment(\.colorScheme, .dark)
    }
}

// MARK: Themes

/// 圆屏主题与固件线值一致：只剩 0 = 墨黑。经典白 16、3D 夜 17、
/// 3D 白 18、暗夜象牙 19 均已随固件一起删除（17 兼容归一为墨黑），
/// 浅色板与日间布局开关恒为关闭。
enum FaceTheme: Int, CaseIterable, Identifiable {
    case ink = 0
    /// 固件 nav_style 20。版式与墨黑完全不同（顶部大号车速、整圈边缘环、地图底），
    /// 由 `MotoNavFaceCanvas` 按固件常量单独渲染，不走 RoundFaceCanvas。
    case motoNav = 20

    var id: Int { rawValue }
    var isLight: Bool { false }
    var usesStreetLayout: Bool { false }
    var title: String { self == .motoNav ? "MotoNav" : "墨黑" }
    var shortTitle: String { title }
    var palette: FacePalette { .ink }
    var metrics: FaceMetrics { .ink }
}

/// Per-theme layout table (design units, 466 canvas).
struct FaceMetrics {
    let distanceBaseline: CGFloat
    let glyphCenterY: CGFloat
    let laneY: CGFloat
    let laneSpacing: CGFloat
    let laneCells: Bool
    let laneGlyphScale: CGFloat
    let laneGlyphStroke: CGFloat
    let signalY: CGFloat
    let discY: CGFloat
    let camera: CGPoint
    let zoneY: CGFloat
    let vehicleY: CGFloat
    var routeWidth: CGFloat
    var routeShadowWidth: CGFloat
    let routeShadowOffsetY: CGFloat

    static let ink = FaceMetrics(
        distanceBaseline: 193, glyphCenterY: 149,
        laneY: 84, laneSpacing: 48, laneCells: true,
        laneGlyphScale: 1, laneGlyphStroke: 6,
        signalY: 178, discY: 268, camera: CGPoint(x: 330, y: 240),
        zoneY: 398, vehicleY: 308,
        routeWidth: 10, routeShadowWidth: 0, routeShadowOffsetY: 0
    )
    static let street = FaceMetrics(
        distanceBaseline: 414, glyphCenterY: 372,
        laneY: 161, laneSpacing: 46, laneCells: true,
        laneGlyphScale: 1, laneGlyphStroke: 4.4,
        signalY: 233, discY: 233, camera: CGPoint(x: 404, y: 233),
        zoneY: 400, vehicleY: 240,
        routeWidth: 8, routeShadowWidth: 18, routeShadowOffsetY: 0
    )
}

/// Colour table for both design sheets; hex values mirror gen.js exactly.
struct FacePalette {
    var bg0: Color
    var bg1: Color
    var bgCenter: UnitPoint
    var bgRadius: CGFloat
    var block: Color
    var blockEdge: Color
    var road: Color
    var roadMajor: Color
    var route: Color
    var routeOpacity: Double
    var routeShadow: Color?
    var routeTail: Color
    var arrow: Color
    var arrowEdge: Color
    var text: Color
    var dim: Color
    var red: Color
    var signalYellow: Color
    var signalGreen: Color
    var green: Color
    var limitRing: Color
    var limitBg: Color
    var limitText: Color
    var ring: Color
    var laneOff: Color
    var signalFace: Color
    var chipFill: Color
    var barTrack: Color
    var speedFace: Color
    var speedRing: Color
    var arcTrack: Color
    var arcSolid: Color
    var arcDot: Color?
    var zoneFill: Color
    var zoneEdge: Color
    var zoneDivider: Color
    var cardFill: Color
    var bezel: Color?

    static let ink = FacePalette(
        bg0: .black, bg1: .black,
        bgCenter: UnitPoint(x: 0.5, y: 0.42), bgRadius: 0.66,
        block: Color(red: 0x10 / 255, green: 0x13 / 255, blue: 0x17 / 255),
        blockEdge: Color(red: 0x17 / 255, green: 0x1B / 255, blue: 0x20 / 255),
        road: Color(red: 0x27 / 255, green: 0x2B / 255, blue: 0x31 / 255),
        roadMajor: Color(red: 0x31 / 255, green: 0x36 / 255, blue: 0x3D / 255),
        route: Color(red: 0xF5 / 255, green: 0xF7 / 255, blue: 0xFA / 255),
        routeOpacity: 0.80,
        routeShadow: nil,
        routeTail: Color(red: 0x6B / 255, green: 0x71 / 255, blue: 0x78 / 255),
        arrow: Color(red: 0xC9 / 255, green: 0xCE / 255, blue: 0xD4 / 255),
        arrowEdge: Color(red: 0x05 / 255, green: 0x07 / 255, blue: 0x0A / 255),
        text: Color(red: 0xF5 / 255, green: 0xF7 / 255, blue: 0xFA / 255),
        dim: Color(red: 0x8A / 255, green: 0x91 / 255, blue: 0x99 / 255),
        red: Color(red: 0xB3 / 255, green: 0x27 / 255, blue: 0x1F / 255),
        signalYellow: Color(red: 0xC7 / 255, green: 0x9A / 255, blue: 0x2A / 255),
        signalGreen: Color(red: 0x2F / 255, green: 0x8F / 255, blue: 0x57 / 255),
        green: Color(red: 0x3B / 255, green: 0xA9 / 255, blue: 0x6E / 255),
        limitRing: Color(red: 0xA6 / 255, green: 0x2B / 255, blue: 0x22 / 255),
        limitBg: Color(red: 0xF4 / 255, green: 0xF6 / 255, blue: 0xF8 / 255),
        limitText: Color(red: 0x1A / 255, green: 0x1D / 255, blue: 0x21 / 255),
        ring: Color.white.opacity(0.06),
        laneOff: Color(red: 0x3A / 255, green: 0x40 / 255, blue: 0x46 / 255),
        signalFace: Color(red: 8 / 255, green: 10 / 255, blue: 12 / 255).opacity(0.42),
        chipFill: Color.white.opacity(0.08),
        barTrack: Color.white.opacity(0.12),
        speedFace: Color.white.opacity(0.10),
        speedRing: Color.white.opacity(0.16),
        arcTrack: Color.white.opacity(0.18),
        arcSolid: Color(red: 0xF5 / 255, green: 0xF7 / 255, blue: 0xFA / 255),
        arcDot: nil,
        zoneFill: Color.white.opacity(0.08),
        zoneEdge: Color.white.opacity(0.14),
        zoneDivider: Color.white.opacity(0.20),
        cardFill: Color.white.opacity(0.08),
        bezel: nil
    )
}

struct RoundFaceCanvas: View {
    let face: RoundFace
    var realMap: Bool = false

    static let black = Color(red: 0x05 / 255, green: 0x06 / 255, blue: 0x07 / 255)
    static let white = Color(red: 0xF3 / 255, green: 0xF4 / 255, blue: 0xEF / 255)
    static let soft = Color(red: 0xAE / 255, green: 0xB2 / 255, blue: 0xB0 / 255)
    static let green = Color(red: 0x69 / 255, green: 0xD4 / 255, blue: 0x94 / 255)

    private var theme: FaceTheme { face.theme }
    private var P: FacePalette { theme.palette }
    private var M: FaceMetrics { theme.metrics }

    var body: some View {
        ZStack {
            if !realMap {
                backgroundGradient
            }
            switch face.content {
            case let .lifecycle(lifecycle):
                lifecycleLayer(lifecycle)
            case let .ride(ride):
                if !realMap {
                    // 街景地图放大到 r217，外圈留黑边并贴屏绘制进度环。
                    mapUnderlay(ride)
                        .frame(width: theme.usesStreetLayout ? 434 : 463,
                               height: theme.usesStreetLayout ? 434 : 463)
                        .clipShape(Circle())
                }
                rideWidgets(ride)
            }
            // 墨黑 bezel: r 214 hairline (#D6DDDC 2 px)。
            if let bezel = P.bezel {
                Circle()
                    .stroke(bezel, lineWidth: 2)
                    .frame(width: 428, height: 428)
            }
            // Outer 1 px rim ring, r 231.5。
            Circle()
                .stroke(P.ring, lineWidth: 1)
                .frame(width: 463, height: 463)
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
        .clipShape(Circle())
    }

    /// 墨黑纯黑；经典浅白由纸面底色 + 细点阵（反相成深点）铺满整屏。
    @ViewBuilder
    private var backgroundGradient: some View {
        if theme == .ink {
            Color.black
        } else {
            Canvas { context, _ in
                for y in stride(from: CGFloat(15), to: RoundFace.canvas, by: 30) {
                    for x in stride(from: CGFloat(15), to: RoundFace.canvas, by: 30) {
                        let dot = CGRect(x: x - 1, y: y - 1, width: 2, height: 2)
                        context.fill(Path(ellipseIn: dot),
                                     with: .color(theme.isLight
                                                  ? .black.opacity(0.05)
                                                  : .white.opacity(0.045)))
                    }
                }
            }
            .frame(width: RoundFace.canvas, height: RoundFace.canvas)
            .background(P.bg0)
        }
    }

    // MARK: Lifecycle (no route yet)

    private func lifecycleLayer(_ lifecycle: RoundFace.Lifecycle) -> some View {
        // Match the physical 466 px face. The phone has no board-battery telemetry.
        ZStack {
            Text("roundDisplay")
                .font(.system(size: 15, weight: .regular))
                .tracking(0.3)
                .foregroundStyle(P.dim)
                .position(x: 233, y: 65)
            lifecycleSymbol(lifecycle)
                .frame(width: 194, height: 194)
                .position(x: 233, y: 194)
            Text(lifecycle.title)
                .font(.system(size: 28, weight: .regular))
                .tracking(0.6)
                .foregroundStyle(lifecycle == .connected ? P.route : P.text)
                .position(x: 233, y: 296)
            Text(lifecycle.subtitle)
                .font(.system(size: 16))
                .foregroundStyle(lifecycle == .connected ? P.route : P.dim)
                .position(x: 233, y: 339)
        }
    }

    private func lifecycleSymbol(_ lifecycle: RoundFace.Lifecycle) -> some View {
        Canvas { context, size in
            // The shared LVGL renderer measures its symbol in a 150-unit square.
            context.scaleBy(x: size.width / 150, y: size.height / 150)
            // 经典浅白：符号整体反相成深墨，否则白线全铺在浅纸面上看不见。
            let ink = theme.isLight
                ? Color(red: 0x11 / 255, green: 0x15 / 255, blue: 0x1A / 255)
                : Color.white
            let cut = theme.isLight
                ? Color(red: 0xF6 / 255, green: 0xF5 / 255, blue: 0xF1 / 255)
                : Color.black
            let graphite = theme.isLight
                ? Color(red: 0xB9 / 255, green: 0xBC / 255, blue: 0xBD / 255)
                : Color(red: 0x30 / 255, green: 0x35 / 255, blue: 0x39 / 255)
            func disc(_ x: CGFloat, _ y: CGFloat, _ diameter: CGFloat, _ color: Color) {
                let rect = CGRect(x: x - diameter / 2, y: y - diameter / 2,
                                  width: diameter, height: diameter)
                context.fill(Path(ellipseIn: rect), with: .color(color))
            }
            func line(_ points: [CGPoint], _ color: Color, width: CGFloat) {
                var path = Path()
                path.addLines(points)
                context.stroke(path, with: .color(color),
                               style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            switch lifecycle {
            case .phoneOffline, .connecting:
                disc(31, 74, 54, Self.soft)
                disc(31, 74, 50, graphite)
                disc(31, 74, 43, cut)
                line([CGPoint(x: 23, y: 82), CGPoint(x: 31, y: 62),
                      CGPoint(x: 39, y: 82), CGPoint(x: 31, y: 78), CGPoint(x: 23, y: 82)],
                     ink, width: 2)
                let phone = CGRect(x: 103, y: 41, width: 34, height: 65)
                context.stroke(Path(roundedRect: phone, cornerRadius: 6),
                               with: .color(ink), lineWidth: 2)
                line([CGPoint(x: 117, y: 46), CGPoint(x: 123, y: 46)], Self.soft, width: 2)
                line([CGPoint(x: 115, y: 101), CGPoint(x: 125, y: 101)], Self.soft, width: 2)
                let ice = Color(red: 0xB8 / 255, green: 0xED / 255, blue: 0xF5 / 255)
                for i in 0..<3 {
                    let opacity = lifecycle == .connecting ? 0.4 + 0.26 * Double(i) : 0.78
                    disc(CGFloat(68 + 11 * i), 74, 3, ice.opacity(opacity))
                }
            case .connected:
                let halo = CGRect(x: 6.5, y: 4.5, width: 137, height: 137)
                context.stroke(Path(ellipseIn: halo), with: .color(Self.green.opacity(0.5)), lineWidth: 3)
                disc(75, 73, 92, Self.green)
                line([CGPoint(x: 53, y: 74), CGPoint(x: 69, y: 89), CGPoint(x: 99, y: 55)],
                     cut, width: 9)
            case .ready, .planning:
                let route = [CGPoint(x: 34, y: 113), CGPoint(x: 50, y: 91),
                             CGPoint(x: 80, y: 98), CGPoint(x: 111, y: 48)]
                line(route, graphite, width: 12)
                line(route, ink, width: 5)
                if lifecycle == .ready {
                    disc(34, 113, 25, ink.opacity(0.74))
                }
                disc(34, 113, 16, ink)
                let end = CGRect(x: 100.5, y: 37.5, width: 21, height: 21)
                context.stroke(Path(ellipseIn: end), with: .color(ink), lineWidth: 5)
                disc(111, 48, 7, ink)
            }
        }
    }

    // MARK: Map underlay

    /// 墨黑 decorative street grid (gen.js `mapBg`, seed 1: rotate -7°, skew
    /// 26 / -14, majors v[1,4] h[2]); 街景使用放大的浅色街区和深色道路。
    private var staticMap: some View {
        Canvas { context, _ in
            var ctx = context
            if theme.usesStreetLayout {
                ctx.translateBy(x: 233, y: 233)
                ctx.rotate(by: .degrees(-4))
                ctx.translateBy(x: -233, y: -233)
                let step: CGFloat = 90
                for row in -1 ... 6 {
                    for col in -1 ... 6 {
                        let x = CGFloat(col) * step + 6
                        let y = CGFloat(row) * step + 6
                        let block = CGRect(x: x, y: y, width: step - 12, height: step - 12)
                        ctx.fill(Path(roundedRect: block, cornerRadius: 4),
                                 with: .color((row + col).isMultiple(of: 2) ? P.block : P.blockEdge))
                        var minorV = Path()
                        minorV.move(to: CGPoint(x: x + step * 0.28, y: y + 8))
                        minorV.addLine(to: CGPoint(x: x + step * 0.28, y: y + step - 8))
                        ctx.stroke(minorV, with: .color(P.blockEdge),
                                   style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        var minorH = Path()
                        minorH.move(to: CGPoint(x: x + 8, y: y + step * 0.62))
                        minorH.addLine(to: CGPoint(x: x + step - 8, y: y + step * 0.62))
                        ctx.stroke(minorH, with: .color(P.blockEdge),
                                   style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    }
                }
                for index in -1 ... 6 {
                    let offset = CGFloat(index) * step
                    var vertical = Path()
                    vertical.move(to: CGPoint(x: offset, y: -40))
                    vertical.addLine(to: CGPoint(x: offset, y: 506))
                    ctx.stroke(vertical, with: .color(index == 2 ? P.roadMajor : P.road),
                               style: StrokeStyle(lineWidth: index == 2 ? 13 : 7))
                    var horizontal = Path()
                    horizontal.move(to: CGPoint(x: -40, y: offset))
                    horizontal.addLine(to: CGPoint(x: 506, y: offset))
                    ctx.stroke(horizontal, with: .color(index == 3 ? P.roadMajor : P.road),
                               style: StrokeStyle(lineWidth: index == 3 ? 13 : 7))
                }
                return
            }
            ctx.translateBy(x: 233, y: 233)
            ctx.rotate(by: .degrees(-7))
            ctx.translateBy(x: -233, y: -233)
            let v: [CGFloat] = [70, 140, 210, 280, 350, 420]
            let h: [CGFloat] = [64, 134, 204, 274, 344, 414]
            for i in 0 ..< v.count - 1 {
                for j in 0 ..< h.count - 1 {
                    let rect = CGRect(x: v[i] + 5, y: h[j] + 5,
                                      width: v[i + 1] - v[i] - 10,
                                      height: h[j + 1] - h[j] - 10)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 4),
                             with: .color(P.block))
                }
            }
            let vMajor: [Int] = [1, 4]
            let hMajor: [Int] = [2]
            for i in v.indices {
                var path = Path()
                path.move(to: CGPoint(x: v[i], y: -40))
                path.addLine(to: CGPoint(x: v[i] + 26, y: 506))
                let major = vMajor.contains(i)
                ctx.stroke(path, with: .color(major ? P.roadMajor : P.road),
                           style: StrokeStyle(lineWidth: major ? 9 : 4))
            }
            for j in h.indices {
                var path = Path()
                path.move(to: CGPoint(x: -40, y: h[j]))
                path.addLine(to: CGPoint(x: 506, y: h[j] - 14))
                let major = hMajor.contains(j)
                ctx.stroke(path, with: .color(major ? P.roadMajor : P.road),
                           style: StrokeStyle(lineWidth: major ? 9 : 4))
            }
            let pois: [CGRect] = [
                CGRect(x: 86, y: 80, width: 40, height: 40),
                CGRect(x: 226, y: 150, width: 40, height: 40),
                CGRect(x: 296, y: 290, width: 40, height: 40),
                CGRect(x: 156, y: 360, width: 40, height: 40),
            ]
            for poi in pois {
                ctx.fill(Path(roundedRect: poi, cornerRadius: 3),
                         with: .color(P.blockEdge))
            }
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    @ViewBuilder
    private func mapUnderlay(_ ride: RoundFace.Ride) -> some View {
        if theme.usesStreetLayout {
            ZStack {
                P.bg0
                if ride.demoState >= 0 || ride.mapRoads.isEmpty {
                    staticMap
                } else {
                    liveMap(ride)
                }
            }
            .frame(width: RoundFace.canvas, height: RoundFace.canvas)
        } else if ride.demoState >= 0 || ride.mapRoads.isEmpty {
            staticMap
        } else {
            liveMap(ride)
        }
    }

    /// Real projected OSM geometry recoloured into the active palette; 街景
    /// keeps roads only (design sheet shows no blocks or captions).
    private func liveMap(_ ride: RoundFace.Ride) -> some View {
        ZStack {
            if !ride.mapBuildings.isEmpty {
                Path { path in
                    for building in ride.mapBuildings where building.points.count >= 3 {
                        guard let first = building.points.first else { continue }
                        path.move(to: first)
                        for point in building.points.dropFirst() {
                            path.addLine(to: point)
                        }
                        path.closeSubpath()
                    }
                }
                .fill(P.block)
                .frame(width: RoundFace.canvas, height: RoundFace.canvas)
            }
            ForEach(Array(ride.mapRoads.enumerated()), id: \.offset) { _, road in
                Path { path in
                    guard let first = road.points.first else { return }
                    path.move(to: first)
                    for point in road.points.dropFirst() {
                        path.addLine(to: point)
                    }
                }
                .stroke(
                    isMajorRoad(road.kind) ? P.roadMajor : P.road,
                    style: StrokeStyle(
                        lineWidth: isMajorRoad(road.kind) ? (theme.usesStreetLayout ? 13 : 9) : (theme.usesStreetLayout ? 7 : 4),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            }
            ForEach(Array(roadNameLabels(ride).enumerated()), id: \.offset) { _, label in
                Text(label.name)
                    .font(.system(size: theme.usesStreetLayout ? 14 : 25, weight: .medium))
                    .foregroundStyle(theme.usesStreetLayout
                                     ? .white
                                     : (theme.isLight ? P.dim : .white.opacity(0.60)))
                    .shadow(color: theme.usesStreetLayout ? P.arrowEdge : .clear, radius: 2)
                    .lineLimit(1)
                    .fixedSize()
                    .position(x: label.point.x, y: label.point.y - 18)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    /// 60% white street captions, mirroring the round display's map labels:
    /// up to three deduplicated names near the rider, major roads first.
    private func roadNameLabels(_ ride: RoundFace.Ride) -> [(name: String, point: CGPoint)] {
        let ordered = ride.mapRoads.sorted {
            isMajorRoad($0.kind) && !isMajorRoad($1.kind)
        }
        var picked: [(name: String, point: CGPoint)] = []
        for road in ordered {
            let name = road.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, road.points.count >= 2 else { continue }
            guard !picked.contains(where: { $0.name == name }) else { continue }
            var anchor = road.points[0]
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for point in road.points {
                let dx = point.x - 233
                let dy = point.y - 233
                let distance = dx * dx + dy * dy
                if distance < bestDistance {
                    bestDistance = distance
                    anchor = point
                }
            }
            guard bestDistance < 150 * 150, anchor.y > 66, anchor.y < 300 else { continue }
            if picked.contains(where: {
                hypot($0.point.x - anchor.x, $0.point.y - anchor.y) < 80
            }) { continue }
            picked.append((name, anchor))
            if picked.count == 3 { break }
        }
        return picked
    }

    private func isMajorRoad(_ kind: String) -> Bool {
        switch kind {
        case "motorway", "motorway_link", "trunk", "trunk_link",
             "primary", "primary_link":
            return true
        default:
            return false
        }
    }

    // MARK: Ride widgets (centres per design sheet §4, 466 grid)

    private func rideWidgets(_ ride: RoundFace.Ride) -> some View {
        ZStack {
            rideBaseWidgets(ride)
            rideStatusOverlay(ride)
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    @ViewBuilder
    private func rideBaseWidgets(_ ride: RoundFace.Ride) -> some View {
        if theme.usesStreetLayout {
            streetRideBaseWidgets(ride)
        } else {
            routeLayer(ride)
            if !ride.lanes.isEmpty {
                laneStrip(ride)
            }
            distanceRow(ride)
            progressArc(ride)
            if ride.signal != .none {
                signalDisc(ride)
            }
            if ride.status == .navigating || ride.status == .rerouting {
                speedDisc(ride)
            }
            cameraIcon
            if ride.speedLimitKPH > 0 {
                limitDisc(ride)
            }
            if ride.zoneActive {
                zoneCard(ride)
            }
        }
    }

    /// 街景导航布局：贴边进度环、顶部车速、车道条、底部转向米数，
    /// 信号灯与限速牌分别挂在圆屏左右中线。
    @ViewBuilder
    private func streetRideBaseWidgets(_ ride: RoundFace.Ride) -> some View {
        routeLayer(ride)
        streetFrameRing(ride)
        if !ride.lanes.isEmpty {
            laneStrip(ride)
        }
        if ride.status != .arrived {
            streetSpeedReadout(ride)
            distanceRow(ride)
        }
        if ride.signal != .none {
            streetSignalDisc(ride)
        }
        if ride.speedLimitKPH > 0 {
            streetLimitDisc(ride)
        }
    }

    /// 贴屏缘的 320° 橙色进度环，未走段为低透明度轨道。
    private func streetFrameRing(_ ride: RoundFace.Ride) -> some View {
        Canvas { context, _ in
            let radius: CGFloat = 226
            let progress = CGFloat(min(1_000, max(0, ride.progressPermille))) / 1_000
            func point(_ degrees: CGFloat) -> CGPoint {
                let radians = degrees * .pi / 180
                return CGPoint(x: 233 + radius * cos(radians),
                               y: 233 + radius * sin(radians))
            }
            func arc(_ start: CGFloat, _ end: CGFloat) -> Path {
                var path = Path()
                var first = true
                var angle = start
                while angle < end {
                    let p = point(angle)
                    if first { path.move(to: p); first = false }
                    else { path.addLine(to: p) }
                    angle += 2
                }
                path.addLine(to: point(end))
                return path
            }
            context.stroke(arc(110, 430), with: .color(P.arcTrack),
                           style: StrokeStyle(lineWidth: 6.5, lineCap: .round))
            if progress > 0 {
                context.stroke(arc(110, 110 + 320 * progress), with: .color(P.arcSolid),
                               style: StrokeStyle(lineWidth: 6.5, lineCap: .round))
            }
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
        .allowsHitTesting(false)
    }

    private func streetSpeedReadout(_ ride: RoundFace.Ride) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(ride.speedKPH)")
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isSpeeding(ride) ? P.red : Color(red: 0x1E / 255, green: 0x93 / 255, blue: 0xB4 / 255))
            Text("km/h")
                .font(.system(size: 12, weight: .semibold))
                .tracking(2)
                .foregroundStyle(P.dim)
        }
        .position(x: 233, y: 100)
    }

    private func streetSignalDisc(_ ride: RoundFace.Ride) -> some View {
        let active: Int
        let color: Color
        switch ride.signal {
        case .green: active = 2; color = P.signalGreen
        case .yellow: active = 1; color = P.signalYellow
        default: active = 0; color = P.red
        }
        return ZStack {
            Circle().fill(P.signalFace).frame(width: 56, height: 56)
            if ride.signal == .red, ride.signalCountdown > 0 {
                Circle().stroke(P.red, lineWidth: 6).frame(width: 42, height: 42)
                Text("\(ride.signalCountdown)")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            } else {
                VStack(spacing: 5) {
                    ForEach(0 ..< 3) { index in
                        Circle()
                            .fill(index == active ? color : .white.opacity(0.20))
                            .frame(width: 9.6, height: 9.6)
                    }
                }
            }
        }
        .position(x: 62, y: 233)
    }

    private func streetLimitDisc(_ ride: RoundFace.Ride) -> some View {
        ZStack {
            Circle().fill(P.limitBg).frame(width: 48, height: 48)
            Circle()
                .stroke(isSpeeding(ride) ? P.red : P.limitRing,
                        lineWidth: isSpeeding(ride) ? 8 : 6.5)
                .frame(width: 38, height: 38)
            Text("\(ride.speedLimitKPH)")
                .font(.system(size: 21, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isSpeeding(ride) ? P.red : P.limitText)
        }
        .position(x: 404, y: 233)
    }

    @ViewBuilder
    private func rideStatusOverlay(_ ride: RoundFace.Ride) -> some View {
        if ride.status == .arrived {
            Text("已到达目的地")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(P.text)
                .fixedSize()
                .position(x: 233, y: 150)
        }
        if ride.status == .rerouting || ride.status == .offline {
            Text(ride.status == .rerouting ? "重新规划中" : "信号弱 · 离线")
                .font(.system(size: 17, weight: .bold))
                .tracking(1)
                .foregroundStyle(P.text)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Capsule().fill(P.chipFill))
                .position(x: 233, y: 330)
        }
    }

    private func isSpeeding(_ ride: RoundFace.Ride) -> Bool {
        ride.speedLimitKPH > 0 && ride.speedKPH > ride.speedLimitKPH
    }

    // MARK: Route, travelled tail and position dart

    /// Demo states reuse the finalized design paths (gen.js S1…S4, per theme);
    /// live rides stroke the projected polyline instead.
    private func routePath(_ ride: RoundFace.Ride) -> Path {
        var path = Path()
        if ride.demoState >= 0 {
            if theme.usesStreetLayout {
                switch ride.demoState {
                case 3:
                    addStreetElbow(right: true, in: &path)
                case 0, 2:
                    path.move(to: CGPoint(x: 233, y: 240))
                    path.addLine(to: CGPoint(x: 233, y: 20))
                default:
                    addStreetElbow(right: false, in: &path)
                }
            } else {
                switch ride.demoState {
                case 0:
                    path.move(to: CGPoint(x: 233, y: M.vehicleY))
                    path.addLine(to: CGPoint(x: 233, y: 196))
                case 2:
                    path.move(to: CGPoint(x: 233, y: M.vehicleY))
                    path.addLine(to: CGPoint(x: 233, y: 252))
                case 3:
                    addRightElbow(to: 356, in: &path)
                default:
                    addRightElbow(to: 356, in: &path)
                }
            }
            return path
        }
        guard ride.route.count >= 2 else { return path }
        path.addLines(ride.route)
        return path
    }

    private func addStreetElbow(right: Bool, in path: inout Path) {
        let direction: CGFloat = right ? 1 : -1
        path.move(to: CGPoint(x: 233, y: 240))
        path.addLine(to: CGPoint(x: 233, y: 214))
        path.addQuadCurve(to: CGPoint(x: 233 + 14 * direction, y: 200),
                          control: CGPoint(x: 233, y: 200))
        path.addLine(to: CGPoint(x: right ? 420 : 46, y: 200))
    }

    private func addRightElbow(to endX: CGFloat, in path: inout Path) {
        let ay = M.vehicleY
        let cornerY = ay - 42
        let dropY = ay - 8
        path.move(to: CGPoint(x: 233, y: ay))
        path.addLine(to: CGPoint(x: 233, y: dropY))
        path.addQuadCurve(to: CGPoint(x: 267, y: cornerY),
                          control: CGPoint(x: 233, y: cornerY))
        path.addLine(to: CGPoint(x: endX, y: cornerY))
    }

    private func addLeftElbow(to endX: CGFloat, in path: inout Path) {
        let ay = M.vehicleY
        path.move(to: CGPoint(x: 233, y: ay))
        path.addLine(to: CGPoint(x: 233, y: ay - 46))
        path.addQuadCurve(to: CGPoint(x: 199, y: ay - 80),
                          control: CGPoint(x: 233, y: ay - 80))
        path.addLine(to: CGPoint(x: endX, y: ay - 80))
    }

    @ViewBuilder
    private func routeLayer(_ ride: RoundFace.Ride) -> some View {
        let path = routePath(ride)
        if !path.isEmpty {
            if theme.usesStreetLayout, let shadow = P.routeShadow {
                path.offsetBy(dx: 0, dy: M.routeShadowOffsetY)
                    .stroke(shadow,
                            style: StrokeStyle(lineWidth: M.routeShadowWidth,
                                               lineCap: .round, lineJoin: .round))
            }
            // 墨黑 10 px 白线；街景 18 px 深紫垫边 + 8 px 品红主线。
            path.stroke(P.route.opacity(P.routeOpacity),
                        style: StrokeStyle(lineWidth: M.routeWidth,
                                           lineCap: .round, lineJoin: .round))
        }
        if theme == .ink {
            // Travelled grey tail: 7 px, ay+14 … ay+26 below the dart.
            Path { tail in
                tail.move(to: CGPoint(x: 233, y: M.vehicleY + 14))
                tail.addLine(to: CGPoint(x: 233, y: M.vehicleY + 26))
            }
            .stroke(P.routeTail,
                    style: StrokeStyle(lineWidth: 7, lineCap: .round))
            positionDart
        } else {
            positionCursor
        }
    }

    /// 墨黑 current-position dart (gen.js `wRoute` cur path), 26×30 rounded
    /// dart in two passes: 7 px dark outline under, 2.5 px body over.
    private var positionDart: some View {
        Canvas { context, _ in
            let ax = 233.0
            let ay = M.vehicleY
            context.translateBy(x: ax, y: ay)
            context.scaleBy(x: 1.25, y: 1.25)
            context.translateBy(x: -ax, y: -ay)
            var dart = Path()
            dart.move(to: CGPoint(x: ax, y: ay - 19))
            dart.addCurve(to: CGPoint(x: ax + 13, y: ay + 11),
                          control1: CGPoint(x: ax + 4, y: ay - 12),
                          control2: CGPoint(x: ax + 10, y: ay + 2))
            dart.addCurve(to: CGPoint(x: ax, y: ay + 5.5),
                          control1: CGPoint(x: ax + 8, y: ay + 9),
                          control2: CGPoint(x: ax + 3, y: ay + 6.5))
            dart.addCurve(to: CGPoint(x: ax - 13, y: ay + 11),
                          control1: CGPoint(x: ax - 3, y: ay + 6.5),
                          control2: CGPoint(x: ax - 8, y: ay + 9))
            dart.addCurve(to: CGPoint(x: ax, y: ay - 19),
                          control1: CGPoint(x: ax - 10, y: ay + 2),
                          control2: CGPoint(x: ax - 4, y: ay - 12))
            dart.closeSubpath()
            context.fill(dart, with: .color(P.arrowEdge))
            context.stroke(dart, with: .color(P.arrowEdge),
                           style: StrokeStyle(lineWidth: 7, lineJoin: .round))
            context.fill(dart, with: .color(P.arrow))
            context.stroke(dart, with: .color(P.arrow),
                           style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    /// 街景位置箭头：深紫垫描边 + 白色实心箭头。
    private var positionCursor: some View {
        Canvas { context, _ in
            let ax = 233.0
            let ay = M.vehicleY
            context.translateBy(x: ax, y: ay)
            context.scaleBy(x: 1.25, y: 1.25)
            context.translateBy(x: -ax, y: -ay)
            var cursor = Path()
            cursor.move(to: CGPoint(x: ax, y: ay - 17))
            cursor.addLine(to: CGPoint(x: ax + 12, y: ay + 13))
            cursor.addLine(to: CGPoint(x: ax, y: ay + 6))
            cursor.addLine(to: CGPoint(x: ax - 12, y: ay + 13))
            cursor.closeSubpath()
            context.fill(cursor, with: .color(P.arrowEdge))
            context.stroke(cursor, with: .color(P.arrowEdge),
                           style: StrokeStyle(lineWidth: 11, lineJoin: .round))
            context.fill(cursor, with: .color(P.arrow))
            context.stroke(cursor, with: .color(P.arrow),
                           style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    // MARK: Lane strip (墨黑 centre 233,84 · 街景 233,161)

    private func laneStrip(_ ride: RoundFace.Ride) -> some View {
        Canvas { context, _ in
            let lanes = Array(ride.lanes.prefix(5))
            guard !lanes.isEmpty else { return }
            if theme.usesStreetLayout {
                context.fill(Path(roundedRect: CGRect(x: 118, y: 136, width: 230, height: 50),
                                                cornerRadius: 25), with: .color(P.signalFace))
            }
            let startX = 233 - CGFloat(lanes.count - 1) * M.laneSpacing / 2
            for (index, turn) in lanes.enumerated() {
                let cx = startX + CGFloat(index) * M.laneSpacing
                let lit = laneLit(ride, index: index)
                if M.laneCells, lit {
                    let street = theme.usesStreetLayout
                    let cellWidth: CGFloat = min(58, M.laneSpacing * 1.28)
                    let cell = CGRect(x: cx - cellWidth / 2,
                                      y: M.laneY - (street ? 22 : 20),
                                      width: cellWidth,
                                      height: street ? 44 : 40)
                    context.fill(Path(roundedRect: cell, cornerRadius: street ? 22 : 12),
                                 with: .color(P.chipFill))
                }
                drawLaneGlyph(laneKind(turn), cx: cx, cy: M.laneY, on: lit, in: &context)
            }
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    private func laneLit(_ ride: RoundFace.Ride, index: Int) -> Bool {
        if ride.laneLit.indices.contains(index) { return ride.laneLit[index] }
        return index == ride.recommendedLane
    }

    private enum ManeuverKind: Hashable {
        case straight, left, right, slightLeft, slightRight, arrive
    }

    private func laneKind(_ turn: Int) -> ManeuverKind {
        switch turn {
        case 1: return .left
        case 2: return .slightLeft
        case 4: return .slightRight
        case 5: return .right
        default: return .straight
        }
    }

    private func maneuverKind(_ symbol: String?) -> ManeuverKind {
        switch symbol {
        case "arrow.up.left": return .slightLeft
        case "arrow.up.right": return .slightRight
        case "arrow.turn.up.left", "arrow.turn.down.left",
             "arrow.uturn.down": return .left
        case "arrow.turn.up.right", "arrow.turn.down.right",
             "arrow.triangle.turn.up.right.circle": return .right
        case "flag.checkered": return .arrive
        default: return .straight
        }
    }

    /// The classic sheet only draws straight / left / right glyphs.
    private func normalized(_ kind: ManeuverKind) -> ManeuverKind {
        switch kind {
        case .slightLeft: return .left
        case .slightRight: return .right
        case .arrive: return .straight
        default: return kind
        }
    }

    /// Lane glyph shapes from gen.js `laneGlyph`: 墨黑 stroke 6 with lit cells;
    /// 街景车道箭头使用深墨色，推荐车道叠加橙色胶囊。
    private func drawLaneGlyph(_ kind: ManeuverKind, cx: CGFloat, cy: CGFloat,
                               on: Bool, in context: inout GraphicsContext) {
        let color = on ? (theme.usesStreetLayout ? P.text : P.route) : P.laneOff
        if theme.usesStreetLayout {
            var ctx = context
            ctx.translateBy(x: cx, y: cy)
            ctx.scaleBy(x: M.laneGlyphScale, y: M.laneGlyphScale)
            let style = StrokeStyle(lineWidth: M.laneGlyphStroke, lineCap: .round, lineJoin: .round)
            switch normalized(kind) {
            case .straight:
                var shaft = Path()
                shaft.move(to: CGPoint(x: 0, y: 11))
                shaft.addLine(to: CGPoint(x: 0, y: -7))
                ctx.stroke(shaft, with: .color(color), style: style)
                var head = Path()
                head.move(to: CGPoint(x: -5, y: -3))
                head.addLine(to: CGPoint(x: 0, y: -11))
                head.addLine(to: CGPoint(x: 5, y: -3))
                ctx.stroke(head, with: .color(color), style: style)
            case .left, .right:
                ctx.scaleBy(x: kind == .left ? 1 : -1, y: 1)
                var shaft = Path()
                shaft.move(to: CGPoint(x: 4, y: 11))
                shaft.addLine(to: CGPoint(x: 4, y: 1))
                shaft.addQuadCurve(to: CGPoint(x: -2, y: -5),
                                   control: CGPoint(x: 4, y: -5))
                shaft.addLine(to: CGPoint(x: -4, y: -5))
                ctx.stroke(shaft, with: .color(color), style: style)
                var head = Path()
                head.move(to: CGPoint(x: -3, y: -9))
                head.addLine(to: CGPoint(x: -10, y: -5))
                head.addLine(to: CGPoint(x: -3, y: -1))
                ctx.stroke(head, with: .color(color), style: style)
            default:
                break
            }
            return
        }
        let style = StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
        switch normalized(kind) {
        case .straight:
            var shaft = Path()
            shaft.move(to: CGPoint(x: cx, y: cy + 13))
            shaft.addLine(to: CGPoint(x: cx, y: cy - 9))
            context.stroke(shaft, with: .color(color), style: style)
            var head = Path()
            head.move(to: CGPoint(x: cx - 8, y: cy - 1))
            head.addLine(to: CGPoint(x: cx, y: cy - 12))
            head.addLine(to: CGPoint(x: cx + 8, y: cy - 1))
            context.stroke(head, with: .color(color), style: style)
        case .left, .right:
            let dir: CGFloat = kind == .left ? -1 : 1
            var shaft = Path()
            shaft.move(to: CGPoint(x: cx - 10 * dir, y: cy + 13))
            shaft.addLine(to: CGPoint(x: cx - 10 * dir, y: cy + 1))
            shaft.addQuadCurve(to: CGPoint(x: cx - 3 * dir, y: cy - 6),
                               control: CGPoint(x: cx - 10 * dir, y: cy - 6))
            shaft.addLine(to: CGPoint(x: cx + 10 * dir, y: cy - 6))
            context.stroke(shaft, with: .color(color), style: style)
            var head = Path()
            head.move(to: CGPoint(x: cx + 4 * dir, y: cy - 12))
            head.addLine(to: CGPoint(x: cx + 12 * dir, y: cy - 6))
            head.addLine(to: CGPoint(x: cx + 4 * dir, y: cy))
            context.stroke(head, with: .color(color), style: style)
        default:
            break
        }
    }

    // MARK: Maneuver + distance row (v4.0: 122 px condensed digits)

    /// Group centred on 233 at gen.js `wDistance` (wi 34/54 ×1.15, dw 48/char,
    /// uw 24, g1 14, g2 3); digit glyph height 88 matches the arrow; baseline
    /// 193 (墨黑) / 414 (街景), glyph centre 149 / 372。
    @ViewBuilder
    private func distanceRow(_ ride: RoundFace.Ride) -> some View {
        if ride.status != .arrived,
           let symbol = ride.maneuverSymbol,
           !ride.distanceValue.isEmpty {
            let kind = normalized(maneuverKind(symbol))
            let sc: CGFloat = 1.15
            let iconWidth: CGFloat = (kind == .straight ? 34 : 54) * sc
            let digitWidth: CGFloat = 48
            let unitWidth: CGFloat = 24
            let gapIcon: CGFloat = 14
            let gapUnit: CGFloat = 3
            let numberWidth = CGFloat(ride.distanceValue.count) * digitWidth
            let total = iconWidth + gapIcon + numberWidth + gapUnit + unitWidth
            let x0 = 233 - total / 2
            let iconX = x0 + iconWidth / 2
            let numX = x0 + iconWidth + gapIcon
            let unitX = numX + numberWidth + gapUnit

            // Bahnschrift is unavailable on iOS; the system condensed face is
            // the sanctioned stand-in and is width-fitted to 48 px per digit.
            let digitFont = UIFont.systemFont(ofSize: 122, weight: .medium,
                                              width: .condensed)
            let natural = max(1, Self.textWidth(ride.distanceValue, font: digitFont))
            let unitFont = UIFont.systemFont(ofSize: 30, weight: .semibold)
            let unitTextWidth = Self.textWidth(ride.distanceUnit, font: unitFont)

            ZStack {
                maneuverIcon(kind)
                    .frame(width: iconWidth, height: 76)
                    .position(x: iconX, y: M.glyphCenterY)
                Text(ride.distanceValue)
                    .font(Font(digitFont))
                    .foregroundStyle(P.text)
                    .fixedSize()
                    .scaleEffect(x: numberWidth / natural, y: 1, anchor: .leading)
                    .position(x: numX + natural / 2, y: M.glyphCenterY)
                Text(ride.distanceUnit)
                    .font(Font(unitFont))
                    .foregroundStyle(P.dim)
                    .fixedSize()
                    .position(x: unitX + unitTextWidth / 2,
                              y: M.distanceBaseline - 10.5)
            }
        }
    }

    private static func textWidth(_ text: String, font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// Maneuver glyph from gen.js `maneuverGlyph` (shared by both themes):
    /// ×1.15, 13 px visual stroke, turn glyphs shifted −20·dir.
    private func maneuverIcon(_ kind: ManeuverKind) -> some View {
        Canvas { context, size in
            var ctx = context
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            ctx.scaleBy(x: 1.15, y: 1.15)
            let style = StrokeStyle(lineWidth: 13 / 1.15, lineCap: .round,
                                    lineJoin: .round)
            switch kind {
            case .straight:
                var shaft = Path()
                shaft.move(to: CGPoint(x: 0, y: 34))
                shaft.addLine(to: CGPoint(x: 0, y: -24))
                ctx.stroke(shaft, with: .color(theme.usesStreetLayout ? P.arcSolid : P.route), style: style)
                var head = Path()
                head.move(to: CGPoint(x: -16, y: -6))
                head.addLine(to: CGPoint(x: 0, y: -30))
                head.addLine(to: CGPoint(x: 16, y: -6))
                ctx.stroke(head, with: .color(theme.usesStreetLayout ? P.arcSolid : P.route), style: style)
            case .left, .right:
                let dir: CGFloat = kind == .left ? -1 : 1
                var turn = ctx
                turn.translateBy(x: -20 * dir, y: 0)
                var shaft = Path()
                shaft.move(to: CGPoint(x: 0, y: 34))
                shaft.addLine(to: CGPoint(x: 0, y: -6))
                shaft.addQuadCurve(to: CGPoint(x: 12 * dir, y: -18),
                                   control: CGPoint(x: 0, y: -18))
                shaft.addLine(to: CGPoint(x: 34 * dir, y: -18))
                turn.stroke(shaft, with: .color(theme.usesStreetLayout ? P.arcSolid : P.route), style: style)
                var head = Path()
                head.move(to: CGPoint(x: 22 * dir, y: -32))
                head.addLine(to: CGPoint(x: 40 * dir, y: -18))
                head.addLine(to: CGPoint(x: 22 * dir, y: -4))
                turn.stroke(head, with: .color(theme.usesStreetLayout ? P.arcSolid : P.route), style: style)
            default:
                break
            }
        }
    }

    // MARK: 进度弧（与固件 arc_shape / canvas_progress_arc 逐项对应）

    /// 12-24：这里原先画的是「r212 · 112° · 16px 带辉光的胶囊弧」，和固件完全不是
    /// 一回事（固件是 r216.5、跨度 84°、弧身 5px、无辉光、带端点圆点）。现在按固件
    /// `arc_shape()` 的同一套几何重画，并吃手机端主题设置（方位 / 粗细 / 边距 / 圆点）。
    ///
    /// 固件角度约定：屏幕坐标 y 向下、顺时针为正；弧段占 [arc_start - 84, arc_start]，
    /// 实心段表示*剩余*路程，端头 head 从右端往左退。
    @ViewBuilder
    private func progressArc(_ ride: RoundFace.Ride) -> some View {
        let progress = CGFloat(min(1_000, max(0, ride.progressPermille))) / 1_000
        let a = face.arc
        Canvas { context, _ in
            let span: CGFloat = 84
            let half = a.linePx / 2
            let line = a.borderPx / 2
            let ramp: CGFloat = 1.4
            let bandOuter: CGFloat = a.borderPx > 0.05
                ? (half + line) + line + 0.5 * ramp
                : half + ramp
            // 方位：0 默认 / 1 上 / 2 下 / 3 左 / 4 右 —— 中心分别落在 270/90/180/0°。
            let center: CGFloat
            switch a.position {
            case 1: center = 270
            case 2: center = 90
            case 3: center = 180
            case 4: center = 0
            default: center = 270
            }
            let arcStart = center + span / 2
            // 距屏幕边缘的距离：0 = 默认（弧中心线半径 216.5）。
            let margin = a.marginPx > 0 ? a.marginPx : (233 - 216.5 - bandOuter)
            let mid = 233 - margin - bandOuter
            let pathFrom = arcStart - span + half / mid * 57.2958
            let pathTo = arcStart - half / mid * 57.2958
            let head = pathFrom + (pathTo - pathFrom) * (1 - progress)

            func arcPath(_ from: CGFloat, _ to: CGFloat) -> Path {
                var path = Path()
                var first = true
                var degrees = from
                while degrees < to {
                    appendArcPoint(&path, degrees: degrees, radius: mid, first: &first)
                    degrees += 1
                }
                appendArcPoint(&path, degrees: to, radius: mid, first: &first)
                return path
            }

            let solid = Color(red: Double((a.solidHex >> 16) & 0xFF) / 255,
                              green: Double((a.solidHex >> 8) & 0xFF) / 255,
                              blue: Double(a.solidHex & 0xFF) / 255)
            // 常驻弧框（手机端显式设了边框才画）。
            if a.borderPx > 0.05 {
                let ring = Color(red: Double((a.borderHex >> 16) & 0xFF) / 255,
                                 green: Double((a.borderHex >> 8) & 0xFF) / 255,
                                 blue: Double(a.borderHex & 0xFF) / 255)
                context.stroke(arcPath(pathFrom, pathTo),
                               with: .color(ring),
                               style: StrokeStyle(lineWidth: a.linePx + a.borderPx * 2,
                                                  lineCap: .round))
            }
            // 实心段 = 剩余路程。
            if head > pathFrom + 0.01 {
                context.stroke(arcPath(pathFrom, head),
                               with: .color(solid),
                               style: StrokeStyle(lineWidth: a.linePx, lineCap: .round))
                // v5：端点圆点，跟着 head 走。
                if a.dotPx > 0.5 {
                    let rad = head * .pi / 180
                    let dotHex = a.dotHex != 0 ? a.dotHex : a.solidHex
                    let dotColor = Color(red: Double((dotHex >> 16) & 0xFF) / 255,
                                         green: Double((dotHex >> 8) & 0xFF) / 255,
                                         blue: Double(dotHex & 0xFF) / 255)
                    let r = a.dotPx / 2
                    let rect = CGRect(x: 233 + mid * cos(rad) - r,
                                      y: 233 + mid * sin(rad) - r,
                                      width: r * 2, height: r * 2)
                    context.fill(Path(ellipseIn: rect), with: .color(dotColor))
                }
            }
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    private func appendArcPoint(_ path: inout Path, degrees: CGFloat,
                                radius: CGFloat, first: inout Bool) {
        let radians = degrees * .pi / 180
        let point = CGPoint(x: 233 + radius * cos(radians),
                            y: 233 + radius * sin(radians))
        if first {
            path.move(to: point)
            first = false
        } else {
            path.addLine(to: point)
        }
    }

    // MARK: Signal disc (墨黑 72,178 · 街景 72,210)

    /// ⌀60 translucent black face (42% / 21%) + 8 px state ring (red #B3271F /
    /// yellow #C79A2A / green #2F8F57) + 26 px white countdown on baseline
    /// cy+9.5. Only drawn while signal != 0.
    private func signalDisc(_ ride: RoundFace.Ride) -> some View {
        let ringColor: Color
        switch ride.signal {
        case .yellow: ringColor = P.signalYellow
        case .green: ringColor = P.signalGreen
        default: ringColor = P.red
        }
        return ZStack {
            Circle()
                .fill(P.signalFace)
                .frame(width: 60, height: 60)
            Circle()
                .stroke(ringColor, lineWidth: 8)
                .frame(width: 52, height: 52)
            if ride.signalCountdown > 0 {
                Text("\(ride.signalCountdown)")
                    .font(.system(size: 26, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .position(x: 30, y: 30.4)
            }
        }
        .frame(width: 60, height: 60)
        .position(x: 72, y: M.signalY)
    }

    /// Speed disc at (62, discY): ⌀60 face + r26×6 ring + 28 px digits.
    /// 墨黑 face 10% white, ring 16% white, over = 10% red face / 30% red ring;
    /// 街景 face 62% white, ring 14% ink, over turns digits and ring red.
    private func speedDisc(_ ride: RoundFace.Ride) -> some View {
        let speeding = isSpeeding(ride)
        let digitColor: Color
        if theme.usesStreetLayout {
            digitColor = speeding ? P.red : P.text
        } else {
            digitColor = P.text
        }
        return ZStack {
            Circle()
                .fill(speeding ? P.red.opacity(0.10) : P.speedFace)
                .frame(width: 60, height: 60)
            Circle()
                .stroke(speeding ? P.red.opacity(0.30) : P.speedRing, lineWidth: 6)
                .frame(width: 52, height: 52)
            Text("\(ride.speedKPH)")
                .font(.system(size: 28, weight: theme.usesStreetLayout ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(digitColor)
        }
        .position(x: 62, y: M.discY)
    }

    /// Speed camera (电子眼) at gen.js `wCam` centre (330,240 / 330,292): solid
    /// CCTV bullet-cam silhouette, mirrored horizontally.
    private var cameraIcon: some View {
        Canvas { context, _ in
            var base = context
            base.translateBy(x: M.camera.x, y: M.camera.y)
            base.scaleBy(x: -1, y: 1)
            var tilted = base
            tilted.rotate(by: .degrees(30))
            tilted.scaleBy(x: 1.15, y: 1.15)
            tilted.fill(Path(roundedRect: CGRect(x: -14, y: -8, width: 28, height: 13),
                             cornerRadius: 2),
                        with: .color(P.text))
            tilted.fill(Path(roundedRect: CGRect(x: -14, y: 8, width: 18, height: 5),
                             cornerRadius: 2),
                        with: .color(P.text))
            var post = base
            post.scaleBy(x: 1.15, y: 1.15)
            post.fill(Path(roundedRect: CGRect(x: -17, y: 1, width: 5, height: 13),
                           cornerRadius: 1.5),
                      with: .color(P.text))
        }
        .frame(width: RoundFace.canvas, height: RoundFace.canvas)
    }

    /// Speed-limit disc at (404, discY): ⌀60 face + 6 px dark-red ring +
    /// 26 px bold digits. 街景 adds the 1 px cardEdge outline (gen.js `wLimit2`).
    private func limitDisc(_ ride: RoundFace.Ride) -> some View {
        ZStack {
            Circle()
                .fill(P.limitBg)
                .frame(width: 60, height: 60)
            if theme.usesStreetLayout {
                Circle()
                    .stroke(P.zoneEdge, lineWidth: 1)
                    .frame(width: 60, height: 60)
            }
            Circle()
                .stroke(P.limitRing, lineWidth: 6)
                .frame(width: 52, height: 52)
            Text("\(ride.speedLimitKPH)")
                .font(.system(size: 26, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(P.limitText)
        }
        .position(x: 404, y: M.discY)
    }

    // MARK: Zone speed card (墨黑 233,398 · 街景 233,400) · 240×64 rx18

    /// "均速 NN" + divider + "限速 NN" with 22 px labels and 28 px semibold
    /// digits on one baseline (cy+2, digits +3); progress bar 192×5 at cy+18.
    /// The limit number always keeps the primary ink; the average and bar go
    /// red when over the zone limit.
    private func zoneCard(_ ride: RoundFace.Ride) -> some View {
        let averageOver = ride.zoneLimitKPH > 0
            && ride.zoneAverageKPH > ride.zoneLimitKPH
        let progress = CGFloat(min(1_000, max(0, ride.zoneProgressPermille))) / 1_000
        let avgColor = averageOver ? P.red : P.green
        let labelFont = UIFont.systemFont(ofSize: 22)
        let digitFont = UIFont.systemFont(ofSize: 28, weight: .semibold)
        let avgText = "\(ride.zoneAverageKPH)"
        let limitText = "\(ride.zoneLimitKPH)"
        let labelLeft = Self.textWidth("均速 ", font: labelFont)
        let avgWidth = Self.textWidth(avgText, font: digitFont)
        let labelRight = Self.textWidth("限速 ", font: labelFont)
        let limitWidth = Self.textWidth(limitText, font: digitFont)
        return ZStack {
            RoundedRectangle(cornerRadius: 18).fill(P.zoneFill)
            RoundedRectangle(cornerRadius: 18).strokeBorder(P.zoneEdge, lineWidth: 1)
            Group {
                Text("均速 ")
                    .font(Font(labelFont))
                    .foregroundStyle(P.text)
                    .position(x: 102 - avgWidth - labelLeft / 2, y: 26.3)
                Text(avgText)
                    .font(Font(digitFont))
                    .foregroundStyle(avgColor)
                    .position(x: 102 - avgWidth / 2, y: 27.2)
                RoundedRectangle(cornerRadius: 1)
                    .fill(P.zoneDivider)
                    .frame(width: 2, height: 21)
                    .position(x: 120, y: 27.5)
                Text("限速 ")
                    .font(Font(labelFont))
                    .foregroundStyle(P.text)
                    .position(x: 138 + labelRight / 2, y: 26.3)
                Text(limitText)
                    .font(Font(digitFont))
                    .foregroundStyle(P.text)
                    .position(x: 138 + labelRight + limitWidth / 2, y: 27.2)
            }
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2.5).fill(P.barTrack)
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(averageOver ? P.red : P.green)
                    .frame(width: max(5, 192 * progress))
            }
            .frame(width: 192, height: 5)
            .position(x: 120, y: 52.5)
        }
        .frame(width: 240, height: 64)
        .position(x: 233, y: M.zoneY)
    }
}

// MARK: - Speed page (车速 · 墨黑 / 街景)

/// 车速页：旋转刻度环 + 车速量规。彗星、回声弧、光头与光晕已移除；
/// 街景使用纸面/深墨/橙色点缀，并显示时间、日期与限速牌。
struct SpeedFaceView: View {
    var theme: FaceTheme = .ink
    var speedKPH: Int = 45
    /// 距绿 value in g, e.g. -0.03; nil keeps the design mock.
    var gapG: Double? = nil

    var speedLimitKPH: Int = 60

    private var street: Bool { theme.isLight }
    private var P: FacePalette { theme.palette }
    private var trackRing: Color { street ? P.text.opacity(0.10) : .white.opacity(0.06) }
    private var tickInk: Color { street ? P.text.opacity(0.18) : .white.opacity(0.15) }
    private var lampFace: Color { .white.opacity(0.05) }

    private func hex(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255,
              green: Double((v >> 8) & 0xFF) / 255,
              blue: Double(v & 0xFF) / 255)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, _ in
                drawBackground(context)
                drawTicks(context, t: t)
                drawRims(context)
                drawHeader(context)
                drawSpeed(context)
            }
        }
        .frame(width: 466, height: 466)
        .clipShape(Circle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("车速页")
        .accessibilityValue("\(speedKPH) 公里每小时")
    }

    // MARK: Layers

    private func drawBackground(_ context: GraphicsContext) {
        let rect = CGRect(x: 0, y: 0, width: 466, height: 466)
        context.fill(Path(ellipseIn: rect), with: .color(street ? P.bg0 : .black))
        guard street else { return }
        var grid = context
        grid.translateBy(x: 233, y: 233)
        grid.rotate(by: .degrees(-4))
        grid.translateBy(x: -233, y: -233)
        for row in -1 ... 6 {
            for col in -1 ... 6 {
                let block = CGRect(x: CGFloat(col) * 90 + 6, y: CGFloat(row) * 90 + 6,
                                   width: 78, height: 78)
                grid.fill(Path(roundedRect: block, cornerRadius: 4),
                          with: .color((row + col).isMultiple(of: 2) ? P.block : P.blockEdge))
            }
        }
        for index in -1 ... 6 {
            let offset = CGFloat(index) * 90
            var v = Path()
            v.move(to: CGPoint(x: offset, y: -40))
            v.addLine(to: CGPoint(x: offset, y: 506))
            grid.stroke(v, with: .color(P.road), style: StrokeStyle(lineWidth: 7))
            var h = Path()
            h.move(to: CGPoint(x: -40, y: offset))
            h.addLine(to: CGPoint(x: 506, y: offset))
            grid.stroke(h, with: .color(P.road), style: StrokeStyle(lineWidth: 7))
        }
    }

    private func drawTicks(_ context: GraphicsContext, t: TimeInterval) {
        var ticks = context
        ticks.translateBy(x: 233, y: 233)
        ticks.rotate(by: .degrees(t.truncatingRemainder(dividingBy: 14) / 14 * 360))
        ticks.translateBy(x: -233, y: -233)
        let hour = Calendar.current.component(.hour, from: Date()) % 12
        for index in 0 ..< 60 {
            let angle = index * 6
            let major = angle % 30 == 0
            let hourCell = major && ((angle + 90) / 30) % 12 == hour
            let outer: CGFloat = street ? 220 : 206
            let inner: CGFloat = street ? (hourCell ? 202 : major ? 208 : 212) : (major ? 196 : 199)
            var path = Path()
            path.move(to: polar(inner, CGFloat(angle)))
            path.addLine(to: polar(outer, CGFloat(angle)))
            let color = hourCell && street ? P.arcSolid : tickInk
            ticks.stroke(path, with: .color(color.opacity(major ? 1 : 0.55)),
                         style: StrokeStyle(lineWidth: hourCell && street ? 2.4 : (major ? 1.8 : 1),
                                            lineCap: .round))
        }
    }

    private func drawRims(_ context: GraphicsContext) {
        // 彗星、回声弧、光头与光晕已移除；只保留静态轨与车速量规。
        guard street else {
            context.stroke(circlePath(212), with: .color(trackRing),
                           style: StrokeStyle(lineWidth: 7))
            context.stroke(circlePath(188), with: .color(.white.opacity(0.04)),
                           style: StrokeStyle(lineWidth: 5))
            return
        }
        strokeArc(context, r: 196, from: 110, to: 430,
                  color: P.text.opacity(0.10), width: 10)
        let ratio = CGFloat(min(120, max(0, speedKPH))) / 120
        let endAngle: CGFloat = 110 + 320 * ratio
        let progressColor = speedKPH > speedLimitKPH ? P.red : P.arcSolid
        if ratio > 0 {
            strokeArc(context, r: 196, from: 110, to: endAngle,
                      color: progressColor, width: 10)
        }
        let limitAngle: CGFloat = 110 + 320 * CGFloat(min(120, max(0, speedLimitKPH))) / 120
        var limit = Path()
        limit.move(to: polar(189, limitAngle))
        limit.addLine(to: polar(205, limitAngle))
        context.stroke(limit, with: .color(P.red),
                       style: StrokeStyle(lineWidth: 5, lineCap: .round))
        let cursor = polar(196, endAngle)
        context.fill(Path(ellipseIn: CGRect(x: cursor.x - 5, y: cursor.y - 5,
                                            width: 10, height: 10)), with: .color(progressColor))
        context.stroke(Path(ellipseIn: CGRect(x: cursor.x - 8, y: cursor.y - 8,
                                              width: 16, height: 16)), with: .color(.white),
                       style: StrokeStyle(lineWidth: 3))
    }

    private func drawHeader(_ context: GraphicsContext) {
        if street {
            let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            let date = DateFormatter.localizedString(from: Date(), dateStyle: .long, timeStyle: .none)
            context.draw(Text(time)
                            .font(.system(size: 40, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(P.text),
                         at: CGPoint(x: 233, y: 132), anchor: .center)
            context.draw(Text(date)
                            .font(.system(size: 12.5, weight: .medium))
                            .tracking(2)
                            .foregroundColor(P.dim),
                         at: CGPoint(x: 233, y: 154), anchor: .center)
            return
        }
        func disc(_ x: CGFloat, _ y: CGFloat, _ d: CGFloat, _ color: Color) {
            context.fill(Path(ellipseIn: CGRect(x: x - d / 2, y: y - d / 2,
                                                width: d, height: d)),
                         with: .color(color))
        }
        func ring(_ x: CGFloat, _ y: CGFloat, _ d: CGFloat, _ color: Color,
                  _ width: CGFloat) {
            context.stroke(Path(ellipseIn: CGRect(x: x - d / 2, y: y - d / 2,
                                                  width: d, height: d)),
                           with: .color(color),
                           style: StrokeStyle(lineWidth: width))
        }
        disc(178, 99, 30, lampFace)
        ring(178, 99, 29, hex(0x2F6078).opacity(0.80), 3)
        ring(178, 99, 19, hex(0x2F6078).opacity(0.40), 2)
        disc(178, 99, 10, hex(0x3A6B40))
        context.draw(Text("加速蓝灯")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(hex(0x2F6078)),
                     at: CGPoint(x: 200, y: 88), anchor: .leading)
        let gapText: String
        if let gapG {
            gapText = String(format: "距绿 %+.2fG", gapG)
        } else {
            gapText = "距绿 -0.03G"
        }
        context.draw(Text(gapText)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(hex(0xD99A42)),
                     at: CGPoint(x: 200, y: 112.8), anchor: .leading)
    }

    private func drawSpeed(_ context: GraphicsContext) {
        let speeding = speedLimitKPH > 0 && speedKPH > speedLimitKPH
        let digitFont = UIFont.systemFont(ofSize: street ? 172 : 196,
                                          weight: .bold, width: .condensed)
        context.draw(Text("\(speedKPH)")
                        .font(Font(digitFont))
                        .foregroundColor(street ? (speeding ? P.red : P.text) : hex(0xF2F5F8)),
                     at: CGPoint(x: 233, y: street ? 300 : 255.4), anchor: .center)
        context.draw(Text("KM/H")
                        .font(.system(size: 17, weight: .semibold))
                        .tracking(5)
                        .foregroundColor(street ? Color(red: 0x1E / 255, green: 0x93 / 255, blue: 0xB4 / 255) : hex(0xF2F5F8)),
                     at: CGPoint(x: 236, y: street ? 330 : 356), anchor: .center)
        if street {
            let limit = CGRect(x: 211, y: 344, width: 44, height: 44)
            context.fill(Path(ellipseIn: limit), with: .color(P.limitBg))
            context.stroke(Path(ellipseIn: limit.insetBy(dx: 4, dy: 4)),
                           with: .color(speeding ? P.red : P.limitRing),
                           style: StrokeStyle(lineWidth: speeding ? 8 : 6.5))
            context.draw(Text("\(speedLimitKPH)")
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(speeding ? P.red : P.limitText),
                         at: CGPoint(x: 233, y: 366), anchor: .center)
            context.draw(Text("均速 52 · 本次 3.2 km")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(P.dim),
                         at: CGPoint(x: 233, y: 408), anchor: .center)
        }
        context.stroke(circlePath(231.5),
                       with: .color(street ? P.text.opacity(0.10) : .white.opacity(0.06)),
                       style: StrokeStyle(lineWidth: 1))
    }

    // MARK: Geometry

    private func polar(_ r: CGFloat, _ deg: CGFloat) -> CGPoint {
        let a = deg * .pi / 180
        return CGPoint(x: 233 + r * cos(a), y: 233 + r * sin(a))
    }

    private func circlePath(_ r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: 233 - r, y: 233 - r,
                               width: 2 * r, height: 2 * r))
    }

    private func strokeArc(_ context: GraphicsContext, r: CGFloat,
                           from a0: CGFloat, to a1: CGFloat,
                           color: Color, width: CGFloat) {
        var ctx = context
        let span = (a1 - a0).truncatingRemainder(dividingBy: 360)
        let total = span >= 0 ? span : span + 360
        var path = Path()
        var a: CGFloat = 0
        while a < total {
            let p = polar(r, a0 + a)
            if a == 0 { path.move(to: p) } else { path.addLine(to: p) }
            a += 2
        }
        path.addLine(to: polar(r, a0 + total))
        ctx.stroke(path, with: .color(color),
                   style: StrokeStyle(lineWidth: width,
                                      lineCap: .round, lineJoin: .round))
    }
}
