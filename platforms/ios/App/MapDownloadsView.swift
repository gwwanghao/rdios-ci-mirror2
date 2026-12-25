import Combine
import Foundation
import MapKit
import MotoNavigationCore
import SwiftUI

struct MapCity: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String
    let boundsWGS84: [Double]

    enum CodingKeys: String, CodingKey {
        case id, name, detail
        case boundsWGS84 = "bounds_wgs84"
    }
}

extension MapCity {
    /// Shaanxi prefecture-level cities covered by the bundled road network.
    /// The online gateway is optional, so these stay downloadable offline.
    static let shaanxiBundled: [MapCity] = [
        MapCity(id: "xian", name: "西安市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [107.40, 33.42, 109.49, 34.45]),
        MapCity(id: "tongchuan", name: "铜川市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [108.50, 34.65, 109.75, 35.55]),
        MapCity(id: "baoji", name: "宝鸡市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [106.30, 33.60, 108.05, 35.10]),
        MapCity(id: "xianyang", name: "咸阳市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [107.40, 34.10, 109.00, 35.35]),
        MapCity(id: "weinan", name: "渭南市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [108.85, 34.10, 110.65, 35.85]),
        MapCity(id: "yanan", name: "延安市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [107.35, 35.20, 110.55, 37.55]),
        MapCity(id: "hanzhong", name: "汉中市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [105.55, 32.30, 107.85, 33.90]),
        MapCity(id: "yulin", name: "榆林市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [107.00, 36.95, 111.25, 39.60]),
        MapCity(id: "ankang", name: "安康市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [108.00, 31.70, 110.20, 33.00]),
        MapCity(id: "shangluo", name: "商洛市", detail: "陕西省 · 内置离线路网",
                boundsWGS84: [108.55, 33.25, 111.00, 34.40]),
    ]
}

@MainActor
final class MapCitySearch: ObservableObject {
    @Published var query = ""
    @Published private(set) var cities: [MapCity] = []
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?
    private let baseURL: URL
    private var task: Task<Void, Never>?
    private var generation = 0

    init(baseURL: URL) { self.baseURL = baseURL }
    deinit { task?.cancel() }

    func search() {
        task?.cancel()
        generation += 1
        let current = generation
        cities = []
        errorMessage = nil
        let keywords = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2 ... 80).contains(keywords.count) else { isSearching = false; return }
        isSearching = true
        var components = URLComponents(url: baseURL.appendingPathComponent("v1/map/cities"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "keywords", value: keywords)]
        let url = components.url!
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                var request = URLRequest(url: url)
                request.timeoutInterval = 20
                let (data, response) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()
                guard let response = response as? HTTPURLResponse,
                      response.statusCode == 200, data.count <= 1_048_576
                else { throw URLError(.badServerResponse) }
                struct Reply: Decodable { let cities: [MapCity] }
                let reply = try JSONDecoder().decode(Reply.self, from: data)
                let valid = reply.cities.prefix(30).filter { city in
                    let b = city.boundsWGS84
                    return b.count == 4 && b.allSatisfy(\.isFinite) && b[0] < b[2] && b[1] < b[3] &&
                        b[0] >= -180 && b[2] <= 180 && b[1] >= -85 && b[3] <= 85
                }
                guard let self, self.generation == current else { return }
                self.cities = Array(valid)
                self.isSearching = false
            } catch {
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.isSearching = false
                self.errorMessage = "暂时无法搜索城市，请检查网络后重试。"
            }
        }
    }
}

/// A province, city or district returned by AMap's district service. The
/// centre is GCJ-02 because the offline map planner and scene both use GCJ.
struct AmapDistrict: Identifiable, Equatable {
    let id: String
    let name: String
    let level: String
    let centerGCJ: GCJ02Point

    var levelTitle: String {
        switch level {
        case "province": return "省"
        case "city": return "市"
        case "district": return "区县"
        default: return ""
        }
    }

    /// A 10 × 10 km square preview around the city centre, in WGS-84 for MapKit.
    var previewBoundsWGS84: [Double] {
        let centre = ChinaCoordinateTransform.gcj02ToWGS84(centerGCJ)
        let latitudeDelta = 5_000.0 / 111_195.0
        let longitudeDelta = latitudeDelta / max(0.2, cos(centre.latitudeDeg * .pi / 180))
        return [centre.longitudeDeg - longitudeDelta, centre.latitudeDeg - latitudeDelta,
                centre.longitudeDeg + longitudeDelta, centre.latitudeDeg + latitudeDelta]
    }
}

@MainActor
final class AmapDistrictSearch: ObservableObject {
    @Published var query = ""
    @Published private(set) var districts: [AmapDistrict] = []
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?
    private let apiKey: String
    private var task: Task<Void, Never>?
    private var generation = 0

    init(apiKey: String) { self.apiKey = apiKey }
    deinit { task?.cancel() }

    func search() {
        task?.cancel()
        generation += 1
        let current = generation
        let keywords = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keywords.count >= 2 else {
            districts = []
            isSearching = false
            errorMessage = nil
            return
        }
        guard !apiKey.isEmpty else {
            districts = []
            isSearching = false
            errorMessage = "请先在设置中填写高德 Key"
            return
        }
        isSearching = true
        errorMessage = nil
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                var components = URLComponents(
                    string: "https://restapi.amap.com/v3/config/district"
                )!
                components.queryItems = [
                    URLQueryItem(name: "keywords", value: keywords),
                    URLQueryItem(name: "subdistrict", value: "0"),
                    URLQueryItem(name: "extensions", value: "base"),
                    URLQueryItem(name: "key", value: apiKey),
                ]
                guard let url = components.url else { throw URLError(.badURL) }
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                let (data, response) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      data.count <= 1_048_576
                else { throw URLError(.badServerResponse) }
                struct Reply: Decodable {
                    let status: String
                    let districts: [District]?
                    struct District: Decodable {
                        let adcode: String?
                        let name: String?
                        let level: String?
                        let center: String?
                    }
                }
                let reply = try JSONDecoder().decode(Reply.self, from: data)
                guard reply.status == "1" else { throw URLError(.badServerResponse) }
                let values = (reply.districts ?? []).compactMap { district -> AmapDistrict? in
                    guard let name = district.name, let level = district.level,
                          ["province", "city", "district"].contains(level),
                          let center = district.center
                    else { return nil }
                    let parts = center.split(separator: ",")
                    guard parts.count == 2,
                          let longitude = Double(parts[0]), let latitude = Double(parts[1]),
                          longitude.isFinite, latitude.isFinite
                    else { return nil }
                    return AmapDistrict(
                        id: district.adcode ?? "\(name)-\(level)",
                        name: name,
                        level: level,
                        centerGCJ: GCJ02Point(longitudeDeg: longitude, latitudeDeg: latitude)
                    )
                }
                guard let self, self.generation == current else { return }
                self.districts = Array(values.prefix(30))
                self.isSearching = false
            } catch {
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.isSearching = false
                self.errorMessage = "暂时无法搜索城市，请检查网络后重试。"
            }
        }
    }
}

struct MapDownloadsView: View {
    @ObservedObject var store: SurroundingMapStore
    let gatewayBaseURL: URL
    let route: [GCJ02Point]
    let destinationName: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MapDownloadsContent(store: store, gatewayBaseURL: gatewayBaseURL, route: route, destinationName: destinationName)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("map-downloads-done")
                    }
                }
        }
        .background(Moto.canvas.ignoresSafeArea())
    }
}

struct MapDownloadsContent: View {
    @ObservedObject var store: SurroundingMapStore
    let gatewayBaseURL: URL
    let route: [GCJ02Point]
    let destinationName: String?
    @State private var planningRoute = false
    @State private var planningError: String?

    var body: some View {
            List {
                Section {
                    Button(action: downloadShaanxi) {
                        HStack(spacing: 14) {
                            MotoRowIcon(systemImage: "map.fill")
                            VStack(alignment: .leading, spacing: 4) {
                                Text("陕西全省离线地图")
                                    .foregroundStyle(Moto.ink)
                                Text("全省路网已内置，点击即可保存使用")
                                    .font(.subheadline).foregroundStyle(Moto.inkSecondary)
                            }
                            Spacer(minLength: 8)
                            if hasShaanxiPack {
                                Label("已下载", systemImage: "checkmark.circle.fill")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Moto.positive)
                            } else {
                                Text("下载")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Moto.ink)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Capsule().fill(Moto.ink.opacity(0.10)))
                            }
                        }
                    }
                    .disabled(hasShaanxiPack)
                    .accessibilityIdentifier("map-download-shaanxi")
                } header: {
                    Text("下载离线地图")
                } footer: {
                    Text("内置数据无需联网，下载后即使没有网络也能在圆屏上显示道路。")
                }
                Section {
                    HStack(spacing: 14) {
                        MotoRowIcon(systemImage: "antenna.radiowaves.left.and.right")
                        VStack(alignment: .leading, spacing: 4) {
                            Text("自动加载周边地图")
                            Text(store.statusText).font(.subheadline).foregroundStyle(Moto.inkSecondary)
                        }
                    }
                } footer: {
                    Text("驾驶时自动加载圆屏周边的道路和建筑。网络不可用时，使用已下载的地图。")
                }
                Section {
                    NavigationLink {
                        MapCitySearchView(store: store, baseURL: gatewayBaseURL)
                    } label: {
                        settingsLabel(store.isOnlineConfigured ? "下载城市地图" : "下载全国城市地图",
                                      systemImage: "building.2")
                    }
                    .accessibilityIdentifier("map-download-city")
                    if route.count >= 2 {
                        Button(action: downloadRoute) {
                            HStack(spacing: 14) {
                                MotoRowIcon(systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(planningRoute ? "正在计算下载范围…" : "下载这条路线周边")
                                        .foregroundStyle(Moto.ink)
                                    Text(destinationName ?? "当前选择的路线")
                                        .font(.subheadline).foregroundStyle(Moto.inkSecondary)
                                }
                            }
                        }
                        .disabled(store.isDownloading || planningRoute)
                        .accessibilityIdentifier("map-download-route")
                    }
                } footer: {
                    Text(store.isOnlineConfigured
                         ? "跨市长途驾驶可先规划路线，只保存沿途约一公里范围的底图。离线底图不包含实时路况，规划新路线仍需要网络。"
                         : "全国城市路网来自 OpenStreetMap（© OpenStreetMap contributors），无需自建地图服务；陕西全省已内置，可离线直接使用。")
                }
                downloadStatus(store)
                if let planningError {
                    Section { Text(planningError).foregroundStyle(.secondary) }
                }
                Section("已保存") {
                    if store.packs.isEmpty {
                        Text("还没有下载城市或路线地图")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.packs) { pack in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(pack.name).font(.headline)
                                Spacer()
                                Image(systemName: pack.isComplete ? "checkmark.circle.fill" : "pause.circle")
                                    .foregroundStyle(pack.isComplete ? Moto.positive : Moto.inkSecondary)
                            }
                            Text(pack.detail).font(.subheadline).foregroundStyle(.secondary)
                            Text(pack.tileCount == 0
                                 ? "内置底图 · 已下载"
                                 : "\(ByteCountFormatter.string(fromByteCount: pack.byteCount, countStyle: .file)) · \(pack.isComplete ? "已下载" : "尚未下载完成")")
                                .font(.footnote).foregroundStyle(.secondary)
                            if !pack.isComplete && !store.isDownloading && store.isOnlineConfigured {
                                Button("继续下载") { store.resume(pack) }.buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 4)
                        .swipeActions {
                            Button("删除", role: .destructive) { store.delete(pack) }
                                .disabled(store.isDownloading)
                        }
                    }
                    Label("陕西全省基础地图 · 随 App 提供", systemImage: "internaldrive")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Section {
                    Button("清理自动缓存") { store.clearTemporaryCache() }
                        .disabled(store.isDownloading)
                } footer: {
                    Text("保留手动下载的地图。自动缓存最多 128 MB，手动下载最多 512 MB；城市与路线共用的数据只保存一份。OpenStreetMap 下载中断时，请删除后重新下载。")
                }
                Section {
                    Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Link("Protomaps 地图数据", destination: URL(string: "https://protomaps.com")!)
                } footer: { Text("建筑和道路的完整程度取决于当地地图数据。") }
            }
            .listStyle(.insetGrouped)
            .motoCanvas()
            .navigationTitle("离线地图")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("map-downloads-sheet")
    }

    private var hasShaanxiPack: Bool {
        store.packs.contains { $0.name == "陕西全省" }
    }

    private func downloadShaanxi() {
        store.saveBundledRegion(name: "陕西全省", detail: "陕西省全省路网 · 内置离线底图")
    }

    private func downloadRoute() {
        planningRoute = true
        planningError = nil
        let points = route
        let name = "前往\(destinationName ?? "目的地")"
        guard points.count >= 2 else {
            planningError = "请先规划一条路线"
            planningRoute = false
            return
        }
        // Shaanxi is bundled in full, so saving this route needs no network.
        if SurroundingMapStore.isCoveredByBundledMap(points) {
            store.saveBundledRegion(name: name, detail: "路线沿途及周边 · 内置路网")
            planningRoute = false
            return
        }
        if store.isOnlineConfigured {
            Task {
                do {
                    let tiles = try await Task.detached(priority: .userInitiated) {
                        try MapTilePlanner.corridorGCJ02(points)
                    }.value
                    store.download(name: name, detail: "所选路线及沿途约一公里", tiles: tiles)
                } catch { planningError = error.localizedDescription }
                planningRoute = false
            }
        } else {
            store.downloadOpenStreetMapRoute(
                name: name,
                detail: "OpenStreetMap 路网 · 沿途约一公里",
                route: points
            )
            planningRoute = false
        }
    }
}

private struct MapCitySearchView: View {
    @ObservedObject var store: SurroundingMapStore
    @StateObject private var search: MapCitySearch
    @StateObject private var districts: AmapDistrictSearch

    init(store: SurroundingMapStore, baseURL: URL) {
        self.store = store
        _search = StateObject(wrappedValue: MapCitySearch(baseURL: baseURL))
        _districts = StateObject(wrappedValue: AmapDistrictSearch(
            apiKey: AppConfiguration.amapAPIKey ?? ""
        ))
    }

    private var searchText: Binding<String> {
        store.isOnlineConfigured ? $search.query : $districts.query
    }

    private var displayedCities: [MapCity] {
        guard !store.isOnlineConfigured else { return search.cities }
        let query = districts.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return MapCity.shaanxiBundled }
        return MapCity.shaanxiBundled.filter {
            $0.name.contains(query) || $0.detail.contains(query)
        }
    }

    var body: some View {
        List {
            if store.isOnlineConfigured {
                if search.isSearching {
                    HStack { ProgressView(); Text("正在搜索城市…").foregroundStyle(.secondary) }
                } else if let message = search.errorMessage {
                    Text(message)
                    Button("重试") { search.search() }
                } else if search.cities.isEmpty {
                    emptyHint(query: search.query)
                } else {
                    ForEach(search.cities) { city in
                        NavigationLink {
                            MapCityDownloadView(store: store, city: city, bundled: false)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(city.name)
                                Text(city.detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("map-city-result-\(city.id)")
                    }
                }
            } else {
                if districts.isSearching {
                    HStack { ProgressView(); Text("正在搜索全国城市…").foregroundStyle(.secondary) }
                } else if let message = districts.errorMessage {
                    Text(message)
                    Button("重试") { districts.search() }
                } else if districts.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Text("输入全国任意城市或区县名称，例如“北京”“上海”“杭州西湖区”。路网来自 OpenStreetMap，下载后无需网络。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Section("陕西省内置城市") {
                        ForEach(displayedCities) { city in
                            NavigationLink {
                                MapCityDownloadView(store: store, city: city, bundled: true)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(city.name)
                                    Text(city.detail).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("map-city-result-\(city.id)")
                        }
                    }
                } else if districts.districts.isEmpty {
                    emptyHint(query: districts.query)
                } else {
                    ForEach(districts.districts) { district in
                        if SurroundingMapStore.isInsideBundledShaanxi(district.centerGCJ) {
                            NavigationLink {
                                MapCityDownloadView(store: store, city: bundledCity(district),
                                                    bundled: true)
                            } label: {
                                districtRow(district, builtIn: true)
                            }
                            .accessibilityIdentifier("map-city-result-\(district.id)")
                        } else {
                            NavigationLink {
                                NationwideCityDownloadView(store: store, district: district)
                            } label: {
                                districtRow(district, builtIn: false)
                            }
                            .accessibilityIdentifier("map-city-result-\(district.id)")
                        }
                    }
                }
            }
        }
        .motoCanvas()
        .navigationTitle(store.isOnlineConfigured ? "下载城市地图" : "下载全国城市地图")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: searchText, prompt: "搜索城市或区县")
        .onChange(of: searchText.wrappedValue) { _ in
            if store.isOnlineConfigured { search.search() } else { districts.search() }
        }
    }

    private func districtRow(_ district: AmapDistrict, builtIn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(district.name)
                if !district.levelTitle.isEmpty {
                    Text(district.levelTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(builtIn
                 ? "陕西省 · 内置离线路网"
                 : "全国 · OpenStreetMap 路网（中心约10公里）")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func bundledCity(_ district: AmapDistrict) -> MapCity {
        MapCity(id: district.id, name: district.name,
                detail: "陕西省 · 内置离线路网",
                boundsWGS84: district.previewBoundsWGS84)
    }

    private func emptyHint(query: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
                    ? "未找到城市" : "添加常用城市",
                systemImage: "building.2"
            )
            .font(.headline)
            Text("输入城市或区县名称，例如“西安”“上海”“雁塔区”。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }
}

private struct MapCityDownloadView: View {
    @ObservedObject var store: SurroundingMapStore
    let city: MapCity
    let bundled: Bool
    @State private var tiles: [MapTileID] = []
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                DownloadAreaMap(region: region, corners: corners)
                    .frame(height: 260)
                    .listRowInsets(EdgeInsets())
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("\(city.name)离线地图下载范围")
                LabeledContent("下载区域", value: city.detail)
            } footer: {
                Text(bundled
                     ? "该区域路网已内置在 App 中，保存后无需网络即可使用。"
                     : "蓝框内的道路和建筑将保存在手机。范围覆盖所选城市或区县，边缘可能包括部分相邻地区。")
            }
            Section {
                if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
                Button(bundled ? "保存内置离线地图" : "下载地图") {
                    if bundled {
                        store.saveBundledRegion(name: city.name, detail: city.detail)
                    } else {
                        store.download(name: city.name, detail: city.detail, tiles: tiles)
                    }
                }
                .disabled(bundled ? false : (tiles.isEmpty || store.isDownloading))
                .accessibilityIdentifier("map-city-start-download")
            } footer: {
                Text(bundled
                     ? "内置路网不会占用额外存储，也不需要移动网络。"
                     : "建议连接 Wi-Fi 下载，实际大小会随当地道路和建筑数量变化。范围过大时，可搜索具体区县。")
            }
            downloadStatus(store)
        }
        .motoCanvas()
        .navigationTitle(city.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !bundled else { return }
            do { tiles = try MapTilePlanner.boundsWGS84(city.boundsWGS84) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private var region: MKCoordinateRegion {
        let b = city.boundsWGS84
        return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: (b[1] + b[3]) / 2, longitude: (b[0] + b[2]) / 2),
            span: MKCoordinateSpan(latitudeDelta: (b[3] - b[1]) * 1.15, longitudeDelta: (b[2] - b[0]) * 1.15))
    }

    private var corners: [CLLocationCoordinate2D] {
        let b = city.boundsWGS84
        return [(b[1], b[0]), (b[1], b[2]), (b[3], b[2]), (b[3], b[0])].map {
            CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1)
        }
    }
}

private struct NationwideCityDownloadView: View {
    @ObservedObject var store: SurroundingMapStore
    let district: AmapDistrict

    var body: some View {
        List {
            Section {
                DownloadAreaMap(region: region, corners: corners)
                    .frame(height: 260)
                    .listRowInsets(EdgeInsets())
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("\(district.name)离线地图下载范围")
                LabeledContent("城市", value: district.name)
                LabeledContent("下载范围", value: "中心约 10 × 10 公里")
            } footer: {
                Text("路网来自 OpenStreetMap（© OpenStreetMap contributors），下载后无需网络。市中心以外可再搜索并下载具体区县。")
            }
            Section {
                Button("下载城市路网") {
                    store.downloadOpenStreetMapCity(
                        name: district.name,
                        detail: "OpenStreetMap 路网 · 中心约10公里",
                        centerGCJ: district.centerGCJ
                    )
                }
                .disabled(store.isDownloading)
                .accessibilityIdentifier("map-osm-city-start-download")
            } footer: {
                Text("建议连接 Wi-Fi。离线包只包含道路名称和几何，不含实时路况；需要更新时可删除后重新下载。")
            }
            downloadStatus(store)
        }
        .motoCanvas()
        .navigationTitle(district.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var centre: WGS84Point {
        ChinaCoordinateTransform.gcj02ToWGS84(district.centerGCJ)
    }

    private var region: MKCoordinateRegion {
        let latitudeDelta = 0.09
        let longitudeDelta = latitudeDelta / max(0.2, cos(centre.latitudeDeg * .pi / 180))
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: centre.latitudeDeg,
                                           longitude: centre.longitudeDeg),
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta * 1.2,
                                   longitudeDelta: longitudeDelta * 1.2)
        )
    }

    private var corners: [CLLocationCoordinate2D] {
        let latitudeDelta = 0.045
        let longitudeDelta = latitudeDelta / max(0.2, cos(centre.latitudeDeg * .pi / 180))
        return [
            (centre.latitudeDeg - latitudeDelta, centre.longitudeDeg - longitudeDelta),
            (centre.latitudeDeg - latitudeDelta, centre.longitudeDeg + longitudeDelta),
            (centre.latitudeDeg + latitudeDelta, centre.longitudeDeg + longitudeDelta),
            (centre.latitudeDeg + latitudeDelta, centre.longitudeDeg - longitudeDelta),
        ].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
    }
}

@MainActor @ViewBuilder
private func downloadStatus(_ store: SurroundingMapStore) -> some View {
    if store.isDownloading {
        Section {
            ProgressView(value: store.downloadProgress)
                .accessibilityLabel("地图下载进度")
            Text(store.downloadMessage ?? "正在下载…").font(.subheadline).foregroundStyle(.secondary)
            Button("暂停下载") { store.cancelDownload() }
        }
    } else if let message = store.downloadMessage {
        Section { Text(message).font(.subheadline).foregroundStyle(.secondary) }
    }
}

/// iOS 16-compatible replacement for the SwiftUI `Map` + `MapPolygon` download
/// area preview, which requires the iOS 17 SDK.
private struct DownloadAreaMap: UIViewRepresentable {
    let region: MKCoordinateRegion
    let corners: [CLLocationCoordinate2D]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.mapType = .mutedStandard
        mapView.pointOfInterestFilter = .excludingAll
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.isScrollEnabled = false
        mapView.isZoomEnabled = false
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false
        if corners.count >= 3 {
            mapView.addOverlay(MKPolygon(coordinates: corners, count: corners.count))
        }
        mapView.setRegion(region, animated: false)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {}

    final class Coordinator: NSObject, MKMapViewDelegate {
        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polygon = overlay as? MKPolygon else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolygonRenderer(polygon: polygon)
            renderer.fillColor = Moto.inkUIColor.withAlphaComponent(0.08)
            renderer.strokeColor = Moto.inkUIColor
            renderer.lineWidth = 2
            return renderer
        }
    }
}
