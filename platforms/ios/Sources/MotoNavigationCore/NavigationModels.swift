import Foundation

public struct WGS84Point: Codable, Hashable, Sendable {
    public let coordinateSystem: String
    public let longitudeDeg: Double
    public let latitudeDeg: Double

    public init(longitudeDeg: Double, latitudeDeg: Double) {
        coordinateSystem = "WGS84"
        self.longitudeDeg = longitudeDeg
        self.latitudeDeg = latitudeDeg
    }

    public var isValid: Bool {
        longitudeDeg.isFinite && latitudeDeg.isFinite &&
            (-180 ... 180).contains(longitudeDeg) &&
            (-90 ... 90).contains(latitudeDeg)
    }

    enum CodingKeys: String, CodingKey {
        case coordinateSystem = "coordinate_system"
        case longitudeDeg = "longitude_deg"
        case latitudeDeg = "latitude_deg"
    }
}

public struct GCJ02Point: Codable, Hashable, Sendable {
    public let longitudeDeg: Double
    public let latitudeDeg: Double

    public init(longitudeDeg: Double, latitudeDeg: Double) {
        self.longitudeDeg = longitudeDeg
        self.latitudeDeg = latitudeDeg
    }

    enum CodingKeys: String, CodingKey {
        case longitudeDeg = "longitude_deg"
        case latitudeDeg = "latitude_deg"
    }
}

public struct NavigationFix: Equatable, Sendable {
    public let coordinate: WGS84Point
    public let altitudeM: Double?
    public let horizontalAccuracyM: Double
    public let speedMps: Double?
    public let courseDeg: Double?
    public let timestamp: Date

    public init(
        coordinate: WGS84Point,
        altitudeM: Double? = nil,
        horizontalAccuracyM: Double,
        speedMps: Double? = nil,
        courseDeg: Double? = nil,
        timestamp: Date
    ) {
        self.coordinate = coordinate
        self.altitudeM = altitudeM
        self.horizontalAccuracyM = horizontalAccuracyM
        self.speedMps = speedMps
        self.courseDeg = courseDeg
        self.timestamp = timestamp
    }

    public var speedKph: Double? {
        speedMps.map { max(0, $0) * 3.6 }
    }
}

public struct RouteRequest: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let requestID: UInt32
    public let routeMode: String
    public let origin: WGS84Point
    public let destination: WGS84Point
    public let isReroute: Bool
    public let previousRouteID: String?
    public let destinationPOIID: String?

    public init(
        requestID: UInt32,
        origin: WGS84Point,
        destination: WGS84Point,
        isReroute: Bool = false,
        previousRouteID: String? = nil,
        destinationPOIID: String? = nil
    ) {
        protocolVersion = 1
        self.requestID = requestID
        routeMode = "driving"
        self.origin = origin
        self.destination = destination
        self.isReroute = isReroute
        self.previousRouteID = previousRouteID
        self.destinationPOIID = destinationPOIID
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestID = "request_id"
        case routeMode = "route_mode"
        case origin
        case destination
        case isReroute = "is_reroute"
        case previousRouteID = "previous_route_id"
        case destinationPOIID = "destination_poi_id"
    }
}

public enum ManeuverType: String, Codable, Sendable {
    case unknown
    case `continue`
    case slightLeft = "slight_left"
    case left
    case sharpLeft = "sharp_left"
    case uTurnLeft = "u_turn_left"
    case slightRight = "slight_right"
    case right
    case sharpRight = "sharp_right"
    case uTurnRight = "u_turn_right"
    case roundabout
    case exit
    case arrive
}

public struct RouteManeuver: Codable, Equatable, Sendable, Identifiable {
    public let id: UInt32
    public let type: ManeuverType
    public let routeOffsetM: Double
    public let roadName: String
    public let instruction: String
    public let roundaboutExit: Int

    public init(
        id: UInt32,
        type: ManeuverType,
        routeOffsetM: Double,
        roadName: String,
        instruction: String,
        roundaboutExit: Int = 0
    ) {
        self.id = id
        self.type = type
        self.routeOffsetM = routeOffsetM
        self.roadName = roadName
        self.instruction = instruction
        self.roundaboutExit = roundaboutExit
    }

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case routeOffsetM = "route_offset_m"
        case roadName = "road_name"
        case instruction
        case roundaboutExit = "roundabout_exit"
    }
}

public enum TrafficLevel: String, Codable, Sendable {
    case unknown
    case freeFlow = "free_flow"
    case slow
    case congested
    case severe
}

public struct TrafficSegment: Codable, Equatable, Sendable {
    public let startOffsetM: Double
    public let endOffsetM: Double
    public let level: TrafficLevel

    public init(startOffsetM: Double, endOffsetM: Double, level: TrafficLevel) {
        self.startOffsetM = startOffsetM
        self.endOffsetM = endOffsetM
        self.level = level
    }

    enum CodingKeys: String, CodingKey {
        case startOffsetM = "start_offset_m"
        case endOffsetM = "end_offset_m"
        case level
    }
}

/// A speed camera / enforcement point on the route, for `RouteCameras (0x2A)`
/// (shared/protocol/ble-navigation-v1.md:537-566).
///
/// `kind` deliberately stays a raw `UInt8` so it maps 1:1 onto
/// `moto::ble::CameraKind`
/// (shared/ble_protocol/include/moto/ble_protocol/ble_protocol.hpp:702-709):
/// 0 Fixed 固定测速, 1 Mobile 移动测速, 2 RedLight 闯红灯/电子眼,
/// 3 Section 区间测速, 4 Distance 距离测速, 5 Other.
/// Providers must never invent a kind: an unmappable camera is dropped.
public struct RouteCamera: Codable, Equatable, Sendable {
    public let kind: UInt8
    /// km/h; `nil` means unknown, which the wire encodes as `limit_kph = 0`
    /// (ble_protocol.hpp:713-714) so the round display omits the speed sign.
    public let limitKPH: UInt16?
    /// Metres from the start of the complete route, the same datum as
    /// `NavigationSnapshot.route_progress_m` (ble-navigation-v1.md:554).
    public let routeOffsetM: Double
    /// GCJ-02: AMap returns every coordinate in GCJ-02, the same datum as
    /// `RoutePlan.polyline`, so no `ChinaCoordinateTransform` is applied here.
    public let location: GCJ02Point

    public init(
        kind: UInt8,
        limitKPH: UInt16?,
        routeOffsetM: Double,
        location: GCJ02Point
    ) {
        self.kind = kind
        self.limitKPH = limitKPH
        self.routeOffsetM = routeOffsetM
        self.location = location
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case limitKPH = "limit_kph"
        case routeOffsetM = "route_offset_m"
        case location
    }
}

/// Speed-limit stretch expressed on the same absolute route offsets as
/// `TrafficSegment`. There is no per-segment wire field yet: the snapshot only
/// carries the global `speed_limit_kph` (ble-navigation-v1.md:256), so the BLE
/// sender picks the segment covering `route_progress_m` and uses it to update
/// that single value while the rider advances.
public struct SpeedLimitSegment: Codable, Equatable, Sendable {
    public let startOffsetM: Double
    public let endOffsetM: Double
    public let limitKPH: UInt16

    public init(startOffsetM: Double, endOffsetM: Double, limitKPH: UInt16) {
        self.startOffsetM = startOffsetM
        self.endOffsetM = endOffsetM
        self.limitKPH = limitKPH
    }

    enum CodingKeys: String, CodingKey {
        case startOffsetM = "start_offset_m"
        case endOffsetM = "end_offset_m"
        case limitKPH = "limit_kph"
    }
}

public struct RoutePlan: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let routeID: String
    public let provider: String
    public let coordinateSystem: String
    public let generatedAtMs: UInt64
    public let totalDistanceM: Double
    public let totalDurationS: Int
    /// Optional road speed limit in km/h. Demo routes pin this to a visible
    /// value; live providers may omit it.
    public let speedLimitKPH: UInt16?
    public let polyline: [GCJ02Point]
    public let maneuvers: [RouteManeuver]
    public let traffic: [TrafficSegment]
    /// Enforced list for `RouteCameras (0x2A)`. Empty means "no cameras":
    /// the sender then emits `camera_count = 0`, which the firmware treats as a
    /// full clear (ble-navigation-v1.md:541, 563). The wire caps the list at
    /// `kMaxRouteCameras = 16` (ble_protocol.hpp:63).
    public let cameras: [RouteCamera]
    /// Per-stretch limits when the provider supplies them; `speedLimitKPH`
    /// repeats the stretch covering the route origin so the global field is
    /// never left at 0 by a provider that has segmented data.
    public let speedLimitSegments: [SpeedLimitSegment]
    /// Number of signals on the whole route, when known. AMap only reports this
    /// count (`cost.traffic_lights`), never positions, hence the separate
    /// OpenStreetMap lookup in `RouteTrafficLightProvider`. Used by the sender as
    /// `RouteLights.lights_ahead` (ble-navigation-v1.md:578, ble_protocol.hpp:758-761).
    public let trafficLightCount: UInt16?

    public init(
        routeID: String,
        provider: String,
        coordinateSystem: String = "GCJ-02",
        generatedAtMs: UInt64,
        totalDistanceM: Double,
        totalDurationS: Int,
        speedLimitKPH: UInt16? = nil,
        polyline: [GCJ02Point],
        maneuvers: [RouteManeuver],
        traffic: [TrafficSegment],
        cameras: [RouteCamera] = [],
        speedLimitSegments: [SpeedLimitSegment] = [],
        trafficLightCount: UInt16? = nil
    ) {
        schemaVersion = 1
        self.routeID = routeID
        self.provider = provider
        self.coordinateSystem = coordinateSystem
        self.generatedAtMs = generatedAtMs
        self.totalDistanceM = totalDistanceM
        self.totalDurationS = totalDurationS
        self.speedLimitKPH = speedLimitKPH
        self.polyline = polyline
        self.maneuvers = maneuvers
        self.traffic = traffic
        self.cameras = cameras
        self.speedLimitSegments = speedLimitSegments
        self.trafficLightCount = trafficLightCount
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case routeID = "route_id"
        case provider
        case coordinateSystem = "coordinate_system"
        case generatedAtMs = "generated_at_ms"
        case totalDistanceM = "total_distance_m"
        case totalDurationS = "total_duration_s"
        case speedLimitKPH = "speed_limit_kph"
        case polyline
        case maneuvers
        case traffic
        case cameras
        case speedLimitSegments = "speed_limit_segments"
        case trafficLightCount = "traffic_light_count"
    }
}

public struct RouteEnvelope: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let requestID: UInt32
    public let route: RoutePlan

    public init(requestID: UInt32, route: RoutePlan) {
        protocolVersion = 1
        self.requestID = requestID
        self.route = route
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestID = "request_id"
        case route
    }
}
