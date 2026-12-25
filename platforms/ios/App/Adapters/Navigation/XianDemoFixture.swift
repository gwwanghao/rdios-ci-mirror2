import MotoNavigationCore

struct XianDemoManeuverFixture: Sendable {
    let id: UInt32
    let type: ManeuverType
    let routePointIndex: Int
    let roadName: String
    let instruction: String
}

/// Real OSM geometry from the bundled Shaanxi (Xi'an) road network:
/// eastbound on 凤城八路 through 张家堡环岛, then north on 贞观路.
enum XianDemoFixture {
    static let fixtureID = "osm-shaanxi-xian-fengcheng-badao-v1"
    static let routeID = "demo-xian-fengcheng-badao-v1"
    static let reroutedRouteID = "demo-xian-fengcheng-badao-v1-rerouted"
    static let destinationPOIID = ""
    static let fallbackDurationS = 240
    static let roadAttribution = "道路 © OpenStreetMap contributors"

    static let routeGCJ02: [GCJ02Point] = [
        GCJ02Point(longitudeDeg: 108.9388900, latitudeDeg: 34.3410080),
        GCJ02Point(longitudeDeg: 108.9402780, latitudeDeg: 34.3410260),
        GCJ02Point(longitudeDeg: 108.9446500, latitudeDeg: 34.3410260),
        GCJ02Point(longitudeDeg: 108.9449000, latitudeDeg: 34.3410580),
        GCJ02Point(longitudeDeg: 108.9449690, latitudeDeg: 34.3410930),
        GCJ02Point(longitudeDeg: 108.9454950, latitudeDeg: 34.3414830),
        GCJ02Point(longitudeDeg: 108.9461790, latitudeDeg: 34.3420920),
        GCJ02Point(longitudeDeg: 108.9464600, latitudeDeg: 34.3423140),
        GCJ02Point(longitudeDeg: 108.9468020, latitudeDeg: 34.3424580),
        GCJ02Point(longitudeDeg: 108.9471560, latitudeDeg: 34.3425340),
        GCJ02Point(longitudeDeg: 108.9474950, latitudeDeg: 34.3425200),
        GCJ02Point(longitudeDeg: 108.9477860, latitudeDeg: 34.3424250),
        GCJ02Point(longitudeDeg: 108.9480520, latitudeDeg: 34.3422920),
        GCJ02Point(longitudeDeg: 108.9488760, latitudeDeg: 34.3415980),
        GCJ02Point(longitudeDeg: 108.9494580, latitudeDeg: 34.3411330),
        GCJ02Point(longitudeDeg: 108.9498620, latitudeDeg: 34.3410640),
        GCJ02Point(longitudeDeg: 108.9498730, latitudeDeg: 34.3409640),
        GCJ02Point(longitudeDeg: 108.9604500, latitudeDeg: 34.3409838),
        GCJ02Point(longitudeDeg: 108.9604530, latitudeDeg: 34.3410700),
        GCJ02Point(longitudeDeg: 108.9603970, latitudeDeg: 34.3437120),
        GCJ02Point(longitudeDeg: 108.9603260, latitudeDeg: 34.3458040),
        GCJ02Point(longitudeDeg: 108.9603030, latitudeDeg: 34.3474370),
        GCJ02Point(longitudeDeg: 108.9603220, latitudeDeg: 34.3488640),
    ]

    static let routeWGS84: [WGS84Point] = routeGCJ02.map {
        ChinaCoordinateTransform.gcj02ToWGS84($0)
    }
    static let requestedOriginWGS84 = routeWGS84[0]
    static let requestedDestinationWGS84 = routeWGS84[routeWGS84.count - 1]

    static let maneuvers: [XianDemoManeuverFixture] = [
        XianDemoManeuverFixture(
            id: 1, type: .continue, routePointIndex: 0,
            roadName: "凤城八路", instruction: "沿凤城八路向东行驶"
        ),
        XianDemoManeuverFixture(
            id: 2, type: .roundabout, routePointIndex: 5,
            roadName: "张家堡环岛", instruction: "进入张家堡环岛，沿环岛向东行驶"
        ),
        XianDemoManeuverFixture(
            id: 3, type: .left, routePointIndex: 18,
            roadName: "贞观路", instruction: "左转进入贞观路"
        ),
        XianDemoManeuverFixture(
            id: 4, type: .arrive, routePointIndex: 22,
            roadName: "贞观路（凤城九路路口）", instruction: "到达贞观路凤城九路路口附近"
        ),
    ]
}
