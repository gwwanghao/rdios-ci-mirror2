import Combine
import Foundation
import MachO
import MotoNavigationCore
import UIKit
import WidgetKit

enum RoundDisplayPage: Int, CaseIterable, Codable, Identifiable {
    /// 导航页也可以像其它页一样隐藏、拖到任意位置。
    case navigation = 0, speed = 1, music = 3, carousel = 6, face = 7
    /// 12-25（需求 2）：车辆信息加入「首页展示项」。
    /// 它和天气页一样不占 3bit 的 4 个可拖动槽位（槽位 0..7 已被既有页面
    /// 占满），由固件按开关追加到页序末尾。
    case vehicle = 10

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .navigation: return "导航"
        case .speed: return "车速"
        case .music: return "音乐"
        case .carousel: return "照片轮播"
        case .face: return "表情"
        case .vehicle: return "车辆信息"
        }
    }
    /// 2-bit legacy packing can only carry page ids 0...3.
    var isLegacyPackable: Bool { rawValue <= 3 }
    /// 是否走「追加页」机制（不占 3bit 槽位，由固件按开关追加到末尾）。
    var isAppendedPage: Bool {
        switch self {
        case .vehicle: return true
        default: return false
        }
    }
}

struct RoundDisplayPages: Codable, Equatable {
    var order = RoundDisplayPage.allCases
    var hidden: Set<RoundDisplayPage> = []

    /// 已下线的页面：照片轮播、表情都已从 App 移除，始终不展示、不下发到圆屏。
    static let retiredPages: Set<RoundDisplayPage> = [.carousel, .face]

    /// 生效的隐藏集合 = 用户隐藏 ∪ 已下线页面。
    private var effectiveHidden: Set<RoundDisplayPage> {
        hidden.union(Self.retiredPages)
    }

    var packed: Int16 {
        order.filter { !effectiveHidden.contains($0) && $0.isLegacyPackable }
            .prefix(3)
            .enumerated().reduce(Int16(0)) {
                $0 | (Int16($1.element.rawValue) << ($1.offset * 2))
            }
    }

    func extendedOrder(excluding unsupported: Set<RoundDisplayPage> = []) -> UInt16 {
        // 12-25（需求 2）：追加页（车辆信息）不进 3bit 槽位——它的 page id 10
        // 需要 4 bit，槽位只有 3 bit；而且槽位只有 4 个，既有页面已经占满。
        // 追加页由固件按各自的开关追加到页序末尾，和天气页同一套机制。
        let visible = order.filter {
            !effectiveHidden.contains($0) && !unsupported.contains($0) &&
            !$0.isAppendedPage
        }
        // bit15 标记新格式：导航按用户顺序排，不再隐式置顶；
        // bit12..14 是条目数，bit0..11 是 4 个 3bit 槽位。
        var packed = UInt16(0x8000)
        var slot = 0
        for page in visible.prefix(4) {
            packed |= UInt16(page.rawValue) << (slot * 3)
            slot += 1
        }
        packed |= UInt16(slot) << 12
        return packed
    }

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              var saved = try? JSONDecoder().decode(Self.self, from: data),
              Set(saved.order).count == saved.order.count else { return Self() }
        // Older installations stored compass/camera pages; the decode above then fails
        // and this falls back to the default order, which is what we want.
        // 导航页是后加的：旧存档没有它，补到最前，保持「导航是首页」的旧观感。
        if !saved.order.contains(.navigation) {
            saved.order.insert(.navigation, at: 0)
        }
        saved.order += RoundDisplayPage.allCases.filter { !saved.order.contains($0) }
        // 已下线页面一律归入隐藏，避免旧配置把轮播页推到圆屏。
        saved.hidden.formUnion(Self.retiredPages)
        return saved
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    private static let key = "MotoGPS.RoundDisplayPages.v1"
}

@MainActor
final class NavSamplingModel: ObservableObject {
    @Published private(set) var bleLatest = "等待实时投屏采样…"
    @Published private(set) var producerLatest = "等待高德采集采样…"
    private var bleHistory: [String] = []
    private var producerHistory: [String] = []

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var hasSamples: Bool { !bleHistory.isEmpty || !producerHistory.isEmpty }

    var exportText: String {
        let ble = bleHistory.isEmpty ? "暂无" : bleHistory.joined(separator: "\n")
        let producer = producerHistory.isEmpty ? "暂无" : producerHistory.joined(separator: "\n")
        return "MotoBLE（最近30条）\n\(ble)\n\nMotoNav（最近30条）\n\(producer)"
    }

    func recordBLE(_ text: String) {
        bleLatest = text
        append(text, to: &bleHistory)
    }

    func recordProducer(_ text: String) {
        producerLatest = text
        append(text, to: &producerHistory)
    }

    private func append(_ text: String, to history: inout [String]) {
        let timestamp = Self.timestampFormatter.string(from: Date())
        history.append("\(timestamp) \(text)")
        if history.count > 30 { history.removeFirst(history.count - 30) }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var navigation = MotoNavCoreBridge().snapshot
    @Published private(set) var device = BLEDeviceSnapshot()
    @Published private(set) var displayPages = RoundDisplayPages.load(from: .standard)
    /// 照片轮播同步状态：-1 空闲，否则为 0...1 的总进度。
    @Published private(set) var isSyncingCarousel = false
    @Published private(set) var carouselSyncProgress: Double = 0
    @Published private(set) var carouselSyncError: String?
    private var carouselSyncTask: Task<Void, Never>?
    private var carouselAutoSynced = false
    /// 自定义入口图标组 / 表情视频同步状态。
    @Published private(set) var isSyncingCustomAssets = false
    @Published private(set) var customAssetSyncProgress: Double = 0
    @Published private(set) var customAssetSyncError: String?
    private var customAssetSyncTask: Task<Void, Never>?
    /// 每个圆屏主题（0 墨黑 / 1 街景）的背景：默认 / 纯色 / 照片。
    @Published private(set) var themeBackgroundOptions: [Int: ThemeBackgroundOption] =
        ThemeBackgroundStore.loadOptions()
    @Published private(set) var themeBackgroundPreviews: [Int: UIImage] =
        ThemeBackgroundStore.loadPreviews()
    @Published private(set) var isSyncingThemeBackground = false
    @Published private(set) var themeBackgroundSyncError: String?
    private var themeBackgroundSyncTask: Task<Void, Never>?
    private var themeBackgroundAutoSynced = false
    @Published private(set) var displayBrightness: Int =
        AppModel.restoredPreference("DisplayBrightness", valid: 1...100, fallback: 80)
    @Published private(set) var displayBootLogo: Int =
        AppModel.restoredPreference("DisplayBootLogo", valid: 0...5, fallback: 0)
    /// 圆屏导航主题线值：0 = 墨黑、20 = MotoNav，与固件
    /// `moto_nav_style_t` 一一对应（固件 DisplaySettings.nav_style 白名单
    /// 只放行 0/20）。16 经典白、17 3D 夜、18 3D 白、19 暗夜象牙、24 monav
    /// 均已删除，收到或存有这些旧值一律归一为 0 = 墨黑。
    @Published private(set) var displayTheme: Int =
        AppModel.normalizedTheme(
            AppModel.restoredPreference("DisplayTheme", valid: 0...24, fallback: 0)
        )
    /// 主题卡片槽位 → 圆屏导航主题线值，顺序与设置页两张卡片一致：
    /// 槽位 0 → 墨黑(0)、1 → MotoNav(20)。
    static let displayThemeSlots = [0, 20]
    /// 页面沿用「主题卡片槽位」选择：0 = 墨黑、1 = MotoNav。
    /// 槽位是 0/1，线值是 0/20，二者不能混用（否则会按 20 越界）。
    var displayThemePair: Int {
        AppModel.displayThemeSlots.firstIndex(of: displayTheme) ?? 0
    }
    /// 按时段自动调暗：进入时段后把圆屏亮度切到夜间档，离开后恢复白天档。
    @Published private(set) var nightDimEnabled: Bool =
        UserDefaults.standard.bool(forKey: "rounddisplay.NightDimEnabled")
    @Published private(set) var nightStartMinutes: Int =
        AppModel.restoredPreference("NightStart", valid: 0...1_439, fallback: 22 * 60)
    @Published private(set) var nightEndMinutes: Int =
        AppModel.restoredPreference("NightEnd", valid: 0...1_439, fallback: 6 * 60)
    @Published private(set) var nightBrightness: Int =
        AppModel.restoredPreference("NightBrightness", valid: 1...100, fallback: 25)
    /// 车速页显示门槛（km/h）：低于它显示时间，达到后显示车速。
    @Published private(set) var speedShowThreshold: Int =
        AppModel.restoredPreference("DisplaySpeedShow", valid: 1...199, fallback: 15)
    /// 车速数字变色门槛（km/h）与颜色（0xRRGGBB）。
    @Published private(set) var speedColorThreshold: Int =
        AppModel.restoredPreference("DisplaySpeedColorAt", valid: 1...199, fallback: 60)
    @Published private(set) var speedColorHex: Int =
        AppModel.restoredPreference("DisplaySpeedColor", valid: 1...0xFF_FFFF,
                                    fallback: 0xC2453C)
    /// 消息横幅在圆屏上的停留秒数，固件收到后覆盖默认 5 秒。
    @Published private(set) var noticeHoldSeconds: Int =
        AppModel.restoredPreference("NoticeHoldSeconds", valid: 1...30, fallback: 5)
    /// 圆屏页面切换手势：0 左右滑，1 上下滑。
    @Published private(set) var pageSwipeMode: Int =
        AppModel.restoredPreference("PageSwipeMode", valid: 0...1, fallback: 0)
    /// 圆屏设置页是否显示，由「首页展示项」里的「设置」开关控制，默认开启。
    @Published private(set) var displaySettingsPageEnabled: Bool =
        (UserDefaults.standard.object(forKey: "rounddisplay.SettingsPageEnabled") as? Bool) ?? true
    /// 圆屏天气页是否显示，同样由「首页展示项」里的独立开关控制，默认开启。
    /// 页序的 3bit 槽位（id 0..7）已经排满，天气页和设置页一样不占槽位，
    /// 由固件按这条通道上的勾选追加到页序末尾。
    @Published private(set) var weatherPageEnabled: Bool =
        (UserDefaults.standard.object(forKey: "rounddisplay.WeatherPageEnabled") as? Bool) ?? true
    /// 最近一次抓到的天气快照。连上圆屏时直接推这份缓存，不用干等下一个定时。
    @Published private(set) var weatherSnapshot: RoundWeatherSnapshot?
    /// 音乐页悬浮歌词样式（0x27）：从本地存档恢复，改动即下发，连上再补一次。
    @Published private(set) var lyricStyle: MotoLyricStyle = LyricStyleStore.style
    /// 车辆信息（OBD）：手机连 ELM327 蓝牙盒读 PID，圆屏「车辆信息」页显示。
    /// 会话本身是独立可观察对象，页面直接观察它；这里只负责往圆屏推快照。
    let obd = OBDSession()
    /// 车辆档案 / 油耗累计 / 圆屏开关的落盘。
    let obdStore = OBDStore()
    /// 12-25（需求 2）：圆屏是否显示「车辆信息」页。
    ///
    /// 显隐统一由「首页展示项」的 displayPages.hidden 决定（和导航/车速/音乐
    /// 同一套机制），不再单独存一份开关——两个开关并存迟早会打架。
    /// 这里保留这个计算属性给 OBD 推送链路用。
    var obdRoundPageEnabled: Bool { !displayPages.hidden.contains(.vehicle) }
    /// 车辆档案（品牌 / 车型 / 年款 / 燃油类型 / VIN 等）。
    @Published private(set) var vehicleProfile: VehicleProfile = OBDStore().profile
    /// 油耗统计（怠速 / 行驶 / 瞬时 / 平均 / 长期）。
    @Published private(set) var fuelEconomy: OBDFuelEconomy = OBDStore().economy
    /// 表情页参与轮播的 9 种表情（bit0..8，顺序与固件设计一致），默认全选。
    @Published private(set) var faceExpressionMask: Int = AppModel.restoredFaceMask()
    /// 9 种 NOMI 表情的名称，下标即掩码位与固件轮播顺序。
    static let faceExpressionNames = [
        "墨镜", "牛仔帽", "吉他", "吃面", "烟斗", "糖葫芦", "蛋糕", "猫须", "爱心"
    ]
    /// 高德导航投屏：只在 Wi-Fi 通道可用。启动时一律关闭，不从上次会话
    /// 恢复——蓝牙是默认通道，带电投屏会把蓝牙链路直接挤爆。
    @Published private(set) var amapMirrorEnabled = false
    /// 蓝牙通道只监听并转发高德结构化导航，不传 JPEG 画面。
    /// 12-21 起默认开启：装了越狱插件后，高德一开始导航圆屏就自己出指引，
    /// 不用再进 App 打开关、也不用在 App 里搜地点重新导航一遍。设置页关掉
    /// 后写回 false，长期生效。
    @Published private(set) var bluetoothAmapNavigationEnabled =
        (UserDefaults.standard.object(forKey: "rounddisplay.BluetoothAmapNavigation") as? Bool) ?? true
    /// 最近一次收到插件事件的时间，设置页用它显示「N 秒前」。
    private var mirrorAwaitingSentAt: Date?
    /// 圆屏上此刻是否停在看门狗补的「等待高德导航」占位帧。只有真正发过占位帧
    /// 才需要补 inactive 交还，否则自动模式下每 10 秒就会发一帧没用的。
    private var mirrorPlaceholderShown = false
    /// 用户亲手打开开关后的一分半钟：这段时间允许发占位帧，让圆屏显示
    /// 「等待高德导航」当作「监听已生效」的反馈。自动模式不吃这个反馈，
    /// 否则圆屏会一直卡在导航页。
    private var mirrorWelcomeHoldUntil: Date?
    /// 后台定位/看门狗当前是否已按自动监听跑起来，避免每次蓝牙快照都重开一遍。
    private var mirrorKeepAliveActive = false
    @Published private(set) var mirrorLastEventAt: Date?
    /// 插件是否已通过回环 TCP 发来心跳（确认已注入高德进程），用于排障。
    @Published private(set) var mirrorPluginConnected = false
    /// 本地 47823 监听是否就绪：排障时区分「插件没注入」和「App 没监听」。
    @Published private(set) var mirrorListenerReady = false
    /// 收到圆屏触摸手势的累计次数，用于排障。
    @Published private(set) var mirrorTouchCount = 0
    /// 画面通道：false = BLE（默认），true = 直连圆屏热点走 Wi-Fi TCP。
    /// 圆屏固件分 BLE / Wi-Fi 两种，内部 RAM 放不下两套无线，开关只切 App 侧。
    /// 每次启动都从蓝牙通道开始：Wi-Fi 只在本次会话里手动切换，避免上次
    /// 切过去后重启仍卡在 Wi-Fi。
    @Published private(set) var wifiMirrorEnabled = false
    /// Wi-Fi 直传链路的连接状态文案，直接显示在设置页。
    @Published private(set) var wifiMirrorStatus = "未启用"
    private let naviMirror = NaviMirrorBridge()
    /// 切到高德后保持本 App 的轮询、TCP 接收和 BLE 转发持续运行。
    private let mirrorBackgroundLocation = MirrorBackgroundLocation()
    /// 实时画面 JPEG 的回环 TCP 接收器（插件 → App）。
    private let navFrameReceiver = NavFrameReceiver()
    /// 独立观察对象：采样每秒更新时不刷新整个圆屏设置页。
    let navSampling = NavSamplingModel()
    /// 投屏模式共享偏好域，插件每次抓帧前读取。
    static let navModeDomain = "org.example.motogps.navmode"
    static let navModePlistPath =
        "/var/mobile/Library/Preferences/org.example.motogps.navmode.plist"
    /// 看门狗只在投屏开关打开时跑；高德被杀时收不到结束帧，得自己补 idle。
    private var mirrorWatchdogTimer: Timer?
    private var mirrorLastActiveEvent = false
    /// 计时器每分钟复查一次是否应进入/退出夜间档，保证跨过时段边界时圆屏
    /// 亮度自动切换。
    private var nightDimTimer: Timer?
    /// 天气定时补推 + 单次抓取互斥：高德按 Key 计配额，别让一次慢响应叠出并发请求。
    private var weatherTimer: Timer?
    private var weatherFetching = false
    /// 车辆信息：每秒一次，既把快照推给圆屏，也按空气流量积分油耗。
    private var obdTimer: Timer?
    /// 上一次累计油耗的时刻，用来算这一秒的积分区间。
    private var obdLastIntegrate: Date?
    /// 本轮连接是否已经把天气推过去了，掉线复位、重连再推一次。
    private var weatherPushedForSession = false
    private var lyricPushedForSession = false

    /// Reads a display preference and carries over the pre-rename key once so
    /// an app update keeps the rider's brightness and boot mark.
    nonisolated private static func restoredPreference(
        _ suffix: String,
        valid: ClosedRange<Int>,
        fallback: Int
    ) -> Int {
        let defaults = UserDefaults.standard
        let key = "rounddisplay.\(suffix)"
        if defaults.object(forKey: key) == nil,
           let legacy = defaults.dictionaryRepresentation().keys.first(where: {
               $0 != key && $0.hasSuffix(".\(suffix)")
           }) {
            defaults.set(defaults.integer(forKey: legacy), forKey: key)
            defaults.removeObject(forKey: legacy)
        }
        let saved = defaults.integer(forKey: key)
        return valid.contains(saved) ? saved : fallback
    }

    @Published private(set) var navigationFailure: String?
    @Published private(set) var isNavigationActive = false
    @Published private(set) var isDemoActive = false
    /// Demo-only cruise speed (km/h), adjustable live while the demo runs.
    @Published var demoSpeedKPH: Double = 60 {
        didSet { demoLocationSource?.speedKPH = demoSpeedKPH }
    }
    /// Demo-only average-speed zone, mirrored on the round face while the demo runs.
    @Published var demoZoneEnabled = true {
        didSet { resetZoneAverage() }
    }
    @Published var demoZoneLimitKPH: Double = 60
    @Published var demoZoneDistanceM: Double = 2_000 {
        didSet { demoZoneRemainingM = min(demoZoneRemainingM, demoZoneDistanceM) }
    }
    @Published var demoZoneRemainingM: Double = 760
    @Published private(set) var deviceHeadingDeg: Double?
    @Published private(set) var liveFix: WGS84Point?

    @Published var destinationQuery = ""
    /// Bumped by home-screen widget deep links to focus the search field.
    @Published var searchFocusRequest = 0
    @Published private(set) var placeResults: [PlaceSearchResult] = []
    @Published private(set) var selectedPlace: PlaceSearchResult?
    @Published private(set) var recentPlaces: [PlaceSearchResult] = []
    @Published private(set) var isSearchingPlaces = false
    @Published private(set) var placeSearchFailure: String?
    @Published private(set) var searchLocationStatus: SearchLocationBiasStatus = .preparing
    @Published private(set) var routePreviewCandidates: [RoutePreviewCandidate] = []
    @Published private(set) var selectedRoutePreviewID: String?
    @Published private(set) var routePreviewOrigin: WGS84Point?
    @Published private(set) var isPlanningRoutePreview = false
    @Published private(set) var routePreviewFailure: String?
    @Published private(set) var routeTrafficLights: [RouteTrafficLight] = []
    /// 出行方式。高德路径规划按这个值选接口，选择结果存在手机上。
    @Published private(set) var travelMode: NavigationTravelMode = .driving

    private let bluetooth = ESP32BLECentral()
    private let notificationBridge = PhoneNotificationBridge()
    private let touchGestureForwarder = RemoteTouchGestureForwarder()
    private let liveLocation = CoreLocationNavigationSource()
    private let searchLocation = SearchLocationBiasSource()
    /// 圆屏天气页的数据源，和高德算路/搜索共用同一个 Web 服务 Key。
    private var weatherService: WeatherService?
    private let deviceHeading = DeviceHeadingSource()
    private var liveRouteProvider: AmapDirectRouteProvider
    private var placeProvider: AmapDirectPlaceProvider
    private let mediaController = AppleMusicRemoteController()
    let actionCamera = ActionCameraController()
    let surroundingMap: SurroundingMapStore
    @Published private(set) var amapAPIKey: String?
    @Published private(set) var mapGatewayBaseURL: URL
    @Published private(set) var isUpdatingGateway = false
    private var runtime: SharedNavigationRuntime?
    private var demoLocationSource: DemoNavigationLocationSource?
    // 区间测速的行驶平均速（时间加权）。演示期间随导航快照累计，开关或
    // 重新开始演示时清零。
    private var zoneAvgDistanceM: Double = 0
    private var zoneAvgSeconds: Double = 0
    private var zoneAvgLastMs: UInt64 = 0
    private var placeSearchTask: Task<Void, Never>?
    private var routePreviewTask: Task<Void, Never>?
    private var routePreviewRequestID: UInt32 = 1
    private var routePreviewGeneration: UInt64 = 0
    private let trafficLightProvider = RouteTrafficLightProvider()
    private var trafficLightTask: Task<Void, Never>?
    private var trafficLightKey: String?

    private static let recentPlacesKey = "MotoGPS.RecentPlaces.v1"

    /// 启动期防递归：SwiftUI 首次 layout commit 之前，所有蓝牙 delegate /
    /// 状态变更都只缓冲不派发，等首页完全 settle 之后再一次性 commit。
    /// 越狱机 + GeometryReader 组合下，didBecomeActive 后 CoreBluetooth
    /// 立即连续吐几次 delegate → 每次都 @Published 触发重绘 → UIKit 内部
    /// recursive layout 风暴。必须确保启动关键窗口内 @Published 零变更。
    private var warmupCommitted = false
    private var pendingBluetoothSnapshot: BLEDeviceSnapshot?
    private var pendingWiFiMirrorStatus: String?

    init() {
        Diag.start(context: "AppModel init")
        // 给 SpringBoard 里的插件留一个定位标记，插件据此找到本 App 的
        // Documents 目录（投屏手势接力文件就放在这里）。
        let markerURL = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MotoTouchMarker")
        if !FileManager.default.fileExists(atPath: markerURL.path) {
            FileManager.default.createFile(atPath: markerURL.path, contents: Data())
        }
        let configuredKey = AppConfiguration.amapAPIKey
        amapAPIKey = configuredKey
        liveRouteProvider = AmapDirectRouteProvider(apiKey: configuredKey ?? "")
        let storedTravelMode = NavigationTravelMode.stored
        travelMode = storedTravelMode
        liveRouteProvider.updateTravelMode(storedTravelMode)
        placeProvider = AmapDirectPlaceProvider(apiKey: configuredKey ?? "")
        weatherService = WeatherService(apiKey: configuredKey ?? "")
        let mapGateway = AppConfiguration.gatewayBaseURL
        mapGatewayBaseURL = mapGateway
        surroundingMap = SurroundingMapStore(baseURL: mapGateway)
        recentPlaces = Self.loadRecentPlaces()
        synchronizeDisplaySettings()
        bluetooth.updateFaceSettings(mask: UInt16(faceExpressionMask & 0x1FF))
        startNightDimClock()
        startWeatherClock()
        startObdClock()
        actionCamera.onUpdate = { [weak self] state in
            self?.bluetooth.sendActionCameraState(state)
        }
        deviceHeading.onChange = { [weak self] heading in
            MainWatchdog.count(2) // 罗盘
            self?.deviceHeadingDeg = heading
            self?.runtime?.setDeviceHeading(heading)
        }

        surroundingMap.onScene = { [weak self] scene in
            self?.bluetooth.sendMapScene(scene)
        }

        bluetooth.onSnapshotChange = { [weak self] snapshot in
            guard let self else { return }
            MainWatchdog.count(1) // 蓝牙快照
            if !self.warmupCommitted {
                // 启动关键窗口里只缓冲，绝不派发 @Published。CoreBluetooth
                // didBecomeActive 后会连续吐几次 delegate（恢复 peripheral、
                // 扫描启动、状态切换），全都在同一 runloop 触发。
                self.pendingBluetoothSnapshot = snapshot
                return
            }
            self.commitBluetoothSnapshot(snapshot)
        }
        bluetooth.onNavSample = { [weak self] text in
            self?.navSampling.recordBLE(text)
        }
        bluetooth.onWiFiMirrorStatus = { [weak self] text in
            guard let self else { return }
            if !self.warmupCommitted {
                self.pendingWiFiMirrorStatus = text
                return
            }
            self.wifiMirrorStatus = text
        }
        bluetooth.onTransportModeCorrection = { [weak self] in
            guard let self else { return }
            self.wifiMirrorEnabled = false
            self.wifiMirrorStatus = "圆屏已回到蓝牙通道"
        }
        bluetooth.onWiFiTransportDetected = { [weak self] in
            guard let self else { return }
            self.wifiMirrorEnabled = true
            self.wifiMirrorStatus = "已通过 Wi-Fi 连上圆屏"
            self.syncAmapMirrorToPlugin()
        }
        bluetooth.onTouchGesture = { [weak self] gesture in
            guard let self, self.amapMirrorEnabled else { return }
            self.touchGestureForwarder.send(
                kind: gesture.kind, phase: gesture.phase,
                x: gesture.x, y: gesture.y, scale: gesture.scale
            )
            // 排障用：设置页显示圆屏手势到达次数，区分"固件没发"和"注入没生效"。
            Task { @MainActor [weak self] in
                self?.mirrorTouchCount += 1
            }
        }
        bluetooth.onDeviceCommand = { [weak self] command in
            guard let self else { return .failed }
            switch command.kind {
            case 0:
                // 设置页 / 表情页是固件本地页面，不进入 NavCore；确认命令即可，
                // 固件会保持该页直到用户主动滑出。
                if command.page == 7 || command.page == 8 { return .accepted }
                guard let runtime = self.runtime else { return .invalidState }
                return runtime.selectDisplayPage(rawValue: command.page)
                    ? .accepted
                    : .unsupported
            case 24:
                switch command.settingID {
                case 0:
                    self.setAmapMirrorEnabled(command.settingValue != 0)
                case 1:
                    self.setDisplayTheme(Int(command.settingValue))
                case 2:
                    self.setPageSwipeMode(Int(command.settingValue))
                case 3:
                    self.setDisplayBrightness(Int(command.settingValue))
                case 4:
                    self.setNoticeHoldSeconds(Int(command.settingValue / 1000))
                case 5:
                    self.setDisplayBootLogo(Int(command.settingValue))
                case 6:
                    // 固件已执行重启，这里只确认，不改本地状态。
                    return .accepted
                case 7:
                    guard let mode = AppModel.travelMode(fromWire: Int(command.settingValue))
                    else { return .unsupported }
                    self.setTravelMode(mode)
                case 11:
                    // 圆屏设置页改了建筑显影，只同步手机本地，不再回发，
                    // 避免与设备互相触发。
                    self.applyDeviceMapStyle {
                        $0.buildingsMode = command.settingValue == 0 ? 2 : 1
                    }
                case 13:
                    self.applyDeviceMapStyle {
                        $0.mapMinimal = command.settingValue != 0
                    }
                default:
                    return .unsupported
                }
                return .accepted
            case 20:
                self.surroundingMap.setBrowseFocus(OfflineMapPointE6(latitudeE6: command.browseLatitudeE6,
                                                                     longitudeE6: command.browseLongitudeE6))
                return .accepted
            case 21:
                self.surroundingMap.setBrowseFocus(nil)
                return .accepted
            case 16 ... 19:
                return self.mediaController.handleDeviceCommand(kind: command.kind)
            case MotoBLEProtocolCodec.cameraStartRecordingCommand, MotoBLEProtocolCodec.cameraStopRecordingCommand:
                guard self.device.supportsActionCamera else { return .unsupported }
                let recording = command.kind == MotoBLEProtocolCodec.cameraStartRecordingCommand
                return self.actionCamera.setRecording(recording, token: command.cameraToken) ? .accepted : .invalidState
            default:
                return .unsupported
            }
        }
        mediaController.onStateChange = { [weak self] state in
            self?.bluetooth.sendMediaState(state)
        }
        searchLocation.onLocationChange = { [weak self] point in
            guard let self else { return }
            let query = self.destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if point != nil, self.selectedPlace == nil, query.count >= 2 {
                // A fresh one-shot fix may arrive after a nationwide request
                // has already started. Replace it with a location-biased search
                // without requesting location again and creating a callback loop.
                self.schedulePlaceSearch(query: query, delay: .zero)
            }
            if point != nil, self.selectedPlace != nil,
               self.isPlanningRoutePreview, self.routePreviewTask == nil
            {
                self.beginRoutePreviewRequestIfPossible()
            }
        }
        searchLocation.onStatusChange = { [weak self] status in
            guard let self else { return }
            self.searchLocationStatus = status
            guard self.isPlanningRoutePreview,
                  self.routePreviewTask == nil,
                  self.searchLocation.latestPoint == nil
            else { return }
            if status == .permissionDenied {
                self.failRoutePreview("需要当前位置才能规划路线，请在系统设置中允许定位")
            } else if status == .unavailable {
                self.failRoutePreview("暂时无法获取当前位置，请到开阔位置后重试")
            }
        }

        notificationBridge.onNotification = { [weak self] event in
            self?.forward(event)
        }
        notificationBridge.start()

        // 桥接器内部把回调收敛到主线程；开关关闭时事件直接丢弃。
        naviMirror.onEvent = { [weak self] event in
            self?.handleNaviMirrorEvent(event)
        }
        naviMirror.start()
        // 总开关开启即转发高德导航画面，不再区分实时画面和导航信息。
        navFrameReceiver.onFrame = { [weak self] jpeg, width, height in
            // NavFrameReceiver 已在主线程交付，并且只保留最新待交付帧；
            // 不再为每张 JPEG 多创建一个 Task，避免主线程繁忙时回调积压。
            guard let self, self.amapMirrorEnabled else { return }
            self.mirrorLastEventAt = Date()
            self.mirrorLastActiveEvent = true
            self.bluetooth.sendLiveNavFrame(
                jpeg: jpeg, width: width, height: height
            )
        }
        navFrameReceiver.onSample = { [weak self] text in
            Task { @MainActor [weak self] in
                self?.navSampling.recordProducer(text)
            }
        }
        // 结构化导航数据走 TCP（高德沙盒写不了跨域偏好），复用桥接器解析。
        // 回调在接收队列触发，必须切回主线程：handleNaviMirrorEvent 会改
        // @Published 属性并驱动 CoreBluetooth，后台线程执行会直接闪退。
        navFrameReceiver.onNavEvent = { [weak self] dict in
            Task { @MainActor [weak self] in
                self?.handleNaviMirrorEvent(NaviMirrorBridge.parse(dict))
            }
        }
        // 注入心跳：确认插件已加载进高德进程，驱动排障状态显示。
        navFrameReceiver.onPluginHello = { [weak self] _ in
            Diag.log("plugin hello (MHEL)")
            Task { @MainActor [weak self] in
                self?.mirrorPluginConnected = true
            }
        }
        navFrameReceiver.onListenerState = { [weak self] ready in
            Task { @MainActor [weak self] in
                self?.mirrorListenerReady = ready
            }
        }
        navFrameReceiver.start()
        syncAmapMirrorToPlugin()
        // 保活（后台定位 + 看门狗）等圆屏真的连上再开：没连上时数据没地方送，
        // 而且冷启动第一件事就弹「始终允许定位」的体验太差。
        syncMirrorKeepAlive()

        #if DEBUG
        // Offline UI checks must not request device permissions or contact services.
        if ProcessInfo.processInfo.arguments.contains("--moto-ui-offline") {
            if ProcessInfo.processInfo.arguments.contains("--glimpse-public-preview") {
                recentPlaces = []
            }
            loadDesignFixtureIfRequested()
            return
        }
        #endif
        // Spend the first frames on the interface; radios, location and media
        // observers start a beat later so a cold launch does not stutter.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self else { return }
            // 启动关键窗口结束：把缓冲的蓝牙快照一次性 commit，之后所有
            // delegate 回到正常逐次派发模式。必须在 bluetooth.connect() 之前，
            // 因为 connect() 立即触发的 delegate 还能被我们拦住。
            self.commitWarmup()
            // watchdog 要等首页 commit 完再起来，避免 buildImageTable 挤占
            // SwiftUI 首次 layout 的主线程预算（越狱机叠加 GeometryReader
            // 会把主线程拖进 UIKit 递归 layout 循环）。
            MainWatchdog.start()
            MainWatchdog.mark("boot searchLocation.prepare")
            self.searchLocation.prepare()
            MainWatchdog.mark("boot mediaController.start")
            // 12-21：撤掉启动标记帧。这帧是 12-20 为远程验证「新包在跑 / 媒体
            // 通道通不通」而无条件发上屏的，圆屏音乐页因此在启动时凭空多出
            // 一行 V3|… 诊断字（用户要求移除）。链路是否活着改看下面的
            // watchdog mark，不再占用屏幕。
            if !DiagFlags.isOff("media") {
                self.mediaController.start()
            }
            MainWatchdog.mark("boot bluetooth.connect")
            if !DiagFlags.isOff("ble") { self.bluetooth.connect() }
            MainWatchdog.mark("boot actionCamera.restore")
            if !DiagFlags.isOff("camera") { self.actionCamera.restore() }
            MainWatchdog.mark("boot done")
        }

        #if DEBUG
        // Command-line-only hook for a repeatable phone-to-round-screen smoke
        // test. Normal App launches and the visible demo control are unchanged.
        if ProcessInfo.processInfo.arguments.contains("--moto-demo-on-launch") {
            Task { @MainActor [weak self] in
                self?.startDemoNavigation()
            }
        }
        #endif
    }

    deinit {
        placeSearchTask?.cancel()
        routePreviewTask?.cancel()
    }

    var hasAmapKey: Bool {
        guard let amapAPIKey else { return false }
        return !amapAPIKey.isEmpty
    }

    /// Locking the phone stops location updates unless the rider chose
    /// “Always”; the roundDisplay then silently freezes.
    var needsBackgroundLocation: Bool {
        let listeningAmap = amapMirrorEnabled || bluetoothAmapNavigationEnabled
        let status = listeningAmap
            ? mirrorBackgroundLocation.authorizationStatus
            : liveLocation.authorizationStatus
        return (isNavigationActive || listeningAmap) && status == .authorizedWhenInUse
    }

    func requestBackgroundLocation() {
        if isNavigationActive { liveLocation.requestBackgroundAuthorization() }
        if amapMirrorEnabled || bluetoothAmapNavigationEnabled {
            mirrorBackgroundLocation.requestAlwaysAuthorization()
        }
    }

    func saveAmapKey(_ key: String) async throws {
        guard !isNavigationActive, !isUpdatingGateway else {
            throw AmapKeySettingsError.navigationActive
        }
        let normalized = try AmapKeyConfiguration.save(key)
        isUpdatingGateway = true
        defer { isUpdatingGateway = false }
        clearDestination()
        liveRouteProvider.updateKey(normalized)
        placeProvider.updateKey(normalized)
        weatherService?.updateKey(normalized)
        amapAPIKey = normalized
    }

    /// 切换出行方式并让高德按新方式重新算路。导航中只影响后续偏航重算，
    /// 当前路线保持不变，避免半途把已下发的路线抽掉。
    func setTravelMode(_ mode: NavigationTravelMode) {
        guard mode != travelMode else { return }
        travelMode = mode
        NavigationTravelMode.stored = mode
        liveRouteProvider.updateTravelMode(mode)
        planRoutePreview()
        // 圆屏设置页也能切换导航方式，本地改完同样需要下发同步。
        synchronizeDisplaySettings()
    }

    var deviceReady: Bool {
        if case .connected = device.connection {
            return device.negotiatedProtocol == "V1"
        }
        return false
    }

    /// Navigation can start before BLE is ready. The central retains the newest
    /// snapshot and synchronizes it when the roundDisplay reconnects.
    var canStartNavigation: Bool {
        selectedPlace != nil && selectedRoutePreview != nil && !isPlanningRoutePreview
    }

    var selectedRoutePreview: RoutePreviewCandidate? {
        guard let selectedRoutePreviewID else { return nil }
        return routePreviewCandidates.first { $0.id == selectedRoutePreviewID }
    }

    var mapDownloadRoute: [GCJ02Point] {
        if isNavigationActive { return runtime?.activeRoutePolyline ?? [] }
        return selectedRoutePreview?.route.polyline ?? []
    }

    var hasRoutePreview: Bool {
        !routePreviewCandidates.isEmpty
    }

    var searchBiasAvailable: Bool {
        searchLocationStatus == .available
    }

    var phaseTitle: String {
        if navigationFailure != nil { return "导航需要处理" }
        switch navigation.stateName {
        case "acquiring": return isDemoActive ? "演示即将开始" : "正在获取位置"
        case "planning": return "正在规划路线"
        case "navigating": return isDemoActive ? "正在演示导航" : "导航已发送到圆屏"
        case "rerouting": return "偏航，正在重新规划"
        case "arrived": return isDemoActive ? "演示完成" : "已经到达"
        default: return "准备出发"
        }
    }

    var phaseDetail: String {
        if let navigationFailure { return navigationFailure }
        if isDemoActive, navigation.stateName == "navigating" {
            return deviceReady
                ? "真实西安路网正在同步 · 道路 © OpenStreetMap contributors"
                : "真实西安路网运行中 · 道路 © OpenStreetMap contributors"
        }
        switch navigation.stateName {
        case "acquiring": return "请保持精确定位开启"
        case "planning": return "正在读取高德实时路线与路况"
        case "navigating": return deviceReady ? "手机可以锁屏并放入口袋" : "手机继续导航，圆屏连接后自动同步"
        case "rerouting": return "新路线生成后会自动同步到圆屏"
        case "arrived": return "本次导航已经完成"
        default: return "选择终点后，路线会通过蓝牙发送到圆屏"
        }
    }

    var remainingDistanceText: String {
        formatDistance(navigation.remainingDistanceM)
    }

    var remainingDurationText: String {
        formatDuration(Int(navigation.remainingDurationS))
    }

    var primaryActionTitle: String {
        if isNavigationActive { return "结束导航" }
        if isPlanningRoutePreview { return "正在规划路线" }
        if selectedPlace == nil { return "请先选择终点" }
        if selectedRoutePreview == nil { return "重新规划路线" }
        return "开始导航"
    }

    var activeDestinationName: String {
        isDemoActive ? "roundDisplay 演示路线" : (selectedPlace?.name ?? "目的地")
    }

    var searchScopeText: String {
        switch searchLocationStatus {
        case .available:
            return "已按当前位置优先排序"
        case .preparing:
            return "正在获取当前位置；暂按全国搜索"
        case .permissionDenied:
            return "未获定位权限；暂按全国搜索"
        case .unavailable:
            return "当前位置暂不可用；暂按全国搜索"
        }
    }

    func destinationQueryDidChange() {
        guard !isNavigationActive, !isUpdatingGateway else { return }
        navigationFailure = nil
        let query = destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedPlace?.name == query {
            // Selecting a POI writes its canonical name back into the field.
            // That programmatic change must not immediately launch another
            // search and temporarily disable the Start Navigation action.
            placeSearchTask?.cancel()
            placeResults = []
            isSearchingPlaces = false
            return
        }
        if selectedPlace?.name != query {
            selectedPlace = nil
            clearRoutePreviewState()
        }
        schedulePlaceSearch(query: query, delay: .milliseconds(480))
    }

    func submitDestinationSearch() {
        guard !isNavigationActive, !isUpdatingGateway else { return }
        searchLocation.refresh()
        let query = destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        schedulePlaceSearch(query: query, delay: .zero)
    }

    func selectPlace(_ place: PlaceSearchResult) {
        guard !isUpdatingGateway else { return }
        placeSearchTask?.cancel()
        isSearchingPlaces = false
        placeSearchFailure = nil
        navigationFailure = nil
        selectedPlace = place
        destinationQuery = place.name
        placeResults = []
        remember(place)
        planRoutePreview()
    }

    func clearDestination() {
        guard !isNavigationActive else { return }
        placeSearchTask?.cancel()
        destinationQuery = ""
        selectedPlace = nil
        placeResults = []
        isSearchingPlaces = false
        placeSearchFailure = nil
        navigationFailure = nil
        clearRoutePreviewState()
    }

    func clearRecentPlaces() {
        recentPlaces = []
        UserDefaults.standard.removeObject(forKey: Self.recentPlacesKey)
        Self.recentDefaults.removeObject(forKey: Self.recentPlacesKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func toggleNavigation() {
        if isNavigationActive {
            stopNavigation()
        } else if selectedRoutePreview == nil {
            planRoutePreview()
        } else {
            startNavigation()
        }
    }

    func startNavigation() {
        guard !isUpdatingGateway, hasAmapKey else {
            navigationFailure = "请先在设置中填写高德 Web 服务 Key"
            return
        }
        guard let selectedPlace else {
            navigationFailure = "请先从搜索结果中选择终点"
            return
        }
        guard let selectedRoutePreview else {
            navigationFailure = "请先完成路线规划并选择一条路线"
            return
        }
        guard let routePreviewOrigin else {
            navigationFailure = "路线起点已失效，请重新规划路线"
            planRoutePreview()
            return
        }

        routePreviewTask?.cancel()
        routePreviewTask = nil
        surroundingMap.reset()
        // Prime the mirror map from the planned route immediately, so real
        // navigation shows real roads before NavCore publishes its first
        // route view.
        let mapOrigin = ChinaCoordinateTransform.wgs84ToGCJ02(routePreviewOrigin)
        surroundingMap.update(
            latitudeDeg: mapOrigin.latitudeDeg,
            longitudeDeg: mapOrigin.longitudeDeg,
            routePoints: selectedRoutePreview.route.polyline.map {
                OfflineMapPointE6(
                    latitudeE6: Int32(($0.latitudeDeg * 1_000_000).rounded()),
                    longitudeE6: Int32(($0.longitudeDeg * 1_000_000).rounded())
                )
            }
        )
        runtime?.stop()
        let runtime = SharedNavigationRuntime(
            locationSource: liveLocation,
            routeProvider: PreviewSelectedRouteProvider(
                selectedRoute: selectedRoutePreview.route,
                selectedRouteOrigin: routePreviewOrigin,
                liveProvider: liveRouteProvider
            )
        )
        bind(runtime)
        self.runtime = runtime
        isDemoActive = false
        navigationFailure = nil
        let started = runtime.start(
            destination: selectedPlace.location,
            destinationPOIID: selectedPlace.id.isEmpty ? nil : selectedPlace.id
        )
        isNavigationActive = started
        if started {
            // 12-24：开始导航后清掉搜索框文字（onChange 在 isNavigationActive 为
            // true 时会直接 return，不会动 selectedPlace）。否则导航中点返回最小化后，
            // HomeScreen.isSearching 仍因 destinationQuery 非空而落到搜索页。
            destinationQuery = ""
            placeResults = []
            isSearchingPlaces = false
            // Live rides rotate both the phone map and the round display with
            // the device orientation, so turning responds immediately even
            // while the bike is stationary.
            deviceHeading.start()
            runtime.setDeviceHeading(deviceHeadingDeg)
        } else {
            deviceHeading.stop()
            deviceHeadingDeg = nil
            self.runtime = nil
        }
    }

    func startDemoNavigation() {
        guard !isNavigationActive, !isUpdatingGateway else { return }
        surroundingMap.reset()
        runtime?.stop()
        let demoSession = DemoNavigationSession()
        let demoSource = DemoNavigationLocationSource(
            session: demoSession,
            speedKPH: demoSpeedKPH
        )
        demoLocationSource = demoSource
        let runtime = SharedNavigationRuntime(
            locationSource: demoSource,
            routeProvider: DemoNavigationRouteProvider(
                liveProvider: liveRouteProvider,
                session: demoSession
            )
        )
        bind(runtime)
        self.runtime = runtime
        navigationFailure = nil
        isDemoActive = true
        resetZoneAverage()
        let started = runtime.start(
            destination: XianDemoFixture.requestedDestinationWGS84,
            destinationPOIID: XianDemoFixture.destinationPOIID
        )
        isNavigationActive = started
        if started {
            destinationQuery = ""
            placeResults = []
            isSearchingPlaces = false
            deviceHeading.start()
            runtime.setDeviceHeading(deviceHeadingDeg)
        } else {
            deviceHeading.stop()
            isDemoActive = false
            demoLocationSource = nil
            self.runtime = nil
        }
    }

    func stopNavigation() {
        runtime?.stop()
        runtime = nil
        demoLocationSource = nil
        deviceHeading.stop()
        deviceHeadingDeg = nil
        liveFix = nil
        isNavigationActive = false
        isDemoActive = false
        navigationFailure = nil
        bluetooth.navigationRoadNameFallback = nil
        // 退出导航/演示时立即撤掉区间卡，圆屏把该位置还给当前路名。
        bluetooth.sendZoneState(active: false, avgKPH: 0, limitKPH: 0, progress: 0)
        // 同步撤掉 ghost：0x2C 的 clear 包不带路线令牌，不依赖当前快照，圆屏才会
        // 真的把上一条偏航前路线摘掉，而不是等下一次 route_generation 递增才失效。
        bluetooth.sendGhostRoute(token: 0, polyline: [])
        // NavExtras 同样要显式收尾：token/generation 一起给 0 是协议允许的「无路线」
        // 形态（ble_protocol.cpp:1048-1067），比留着上一条的到达时刻更诚实。
        bluetooth.sendNavExtras(routeID: "", routeGeneration: 0, arrivalUnixS: 0,
                                fasterMin: 0, tripOn: false, progressOn: false,
                                curveOn: false)
        loadTrafficLights(for: nil)
        surroundingMap.reset()
        // Ending navigation used to leave selectedPlace set, so the app stuck
        // on route preview with no obvious way back to the home/search screen.
        // Match the web shell: end → back to destination search.
        clearDestination()
    }

    func selectRoutePreview(_ id: String) {
        guard routePreviewCandidates.contains(where: { $0.id == id }) else { return }
        selectedRoutePreviewID = id
        navigationFailure = nil
        if let selectedRoutePreview {
            loadTrafficLights(for: selectedRoutePreview.route)
        }
    }

    func planRoutePreview() {
        guard !isNavigationActive, !isUpdatingGateway, selectedPlace != nil else { return }
        guard hasAmapKey else {
            failRoutePreview("请先在设置中填写高德 Web 服务 Key")
            return
        }
        routePreviewGeneration &+= 1
        routePreviewTask?.cancel()
        routePreviewTask = nil
        routePreviewCandidates = []
        selectedRoutePreviewID = nil
        routePreviewOrigin = nil
        routePreviewFailure = nil
        navigationFailure = nil
        isPlanningRoutePreview = true
        loadTrafficLights(for: nil)

        if searchLocationStatus == .permissionDenied {
            failRoutePreview("需要当前位置才能规划路线，请在系统设置中允许定位")
            return
        }
        // Reuse the fix captured while searching for the destination. Waiting
        // on a cold high-accuracy GPS request was the longest part of route
        // planning, so a last-known position that is still usable starts the
        // AMap request immediately instead of blocking the preview.
        if searchLocation.freshPoint(maxAge: 30) == nil {
            let lastFixAge = searchLocation.latestPointAt.map {
                Date().timeIntervalSince($0)
            } ?? .infinity
            if lastFixAge <= 300 {
                // Plan from the last-known point now; the one-shot refresh
                // keeps the next plan on a newer fix.
                searchLocation.refresh()
            } else if searchLocation.refreshForRoutePlanning() {
                return
            }
        }
        beginRoutePreviewRequestIfPossible()
    }

    /// 表情勾选：至少保留一种，改为空时忽略。
    func setFaceExpression(_ index: Int, enabled: Bool) {
        guard AppModel.faceExpressionNames.indices.contains(index) else { return }
        var mask = faceExpressionMask
        if enabled {
            mask |= 1 << index
        } else {
            mask &= ~(1 << index)
        }
        guard mask != 0 else { return }
        faceExpressionMask = mask
        UserDefaults.standard.set(mask, forKey: "rounddisplay.FaceMask")
        bluetooth.updateFaceSettings(mask: UInt16(mask & 0x1FF))
    }

    private static func restoredFaceMask() -> Int {
        let stored = UserDefaults.standard.object(forKey: "rounddisplay.FaceMask") as? Int ?? 0x1FF
        let masked = stored & 0x1FF
        return masked != 0 ? masked : 0x1FF
    }

    func setDisplayPage(_ page: RoundDisplayPage, visible: Bool) {
        var pages = displayPages
        if visible { pages.hidden.remove(page) } else { pages.hidden.insert(page) }
        // 至少保留一个可见页，否则圆屏没有任何页面可显示。
        let remaining = pages.order.filter {
            !pages.hidden.contains($0) && !RoundDisplayPages.retiredPages.contains($0)
        }
        guard !remaining.isEmpty else { return }
        saveDisplayPages(pages)
    }

    func moveDisplayPage(_ page: RoundDisplayPage, by offset: Int) {
        var pages = displayPages
        guard let index = pages.order.firstIndex(of: page),
              pages.order.indices.contains(index + offset) else { return }
        pages.order.swapAt(index, index + offset)
        saveDisplayPages(pages)
    }

    func reorderDisplayPages(fromOffsets source: IndexSet, toOffset destination: Int) {
        var pages = displayPages
        // 列表里不显示已下线页面，拖动索引只覆盖可见页；先把可见页摘出来
        // 排序，再把退役页追加回末尾，避免 IndexSet 和完整页序错位。
        var visible = pages.order.filter { !RoundDisplayPages.retiredPages.contains($0) }
        visible.move(fromOffsets: source, toOffset: destination)
        let retired = pages.order.filter { RoundDisplayPages.retiredPages.contains($0) }
        pages.order = visible + retired
        saveDisplayPages(pages)
    }

    private func saveDisplayPages(_ pages: RoundDisplayPages) {
        displayPages = pages
        pages.save(to: .standard)
        synchronizeDisplaySettings()
    }

    // MARK: - 照片轮播同步（已下线，保留空实现避免引用处报错）

    private func handleCarouselConnection(_ snapshot: BLEDeviceSnapshot) {
        // 照片轮播功能已从 App 移除：不再自动推送素材，圆屏页序也已排除该页。
        if case .connected = snapshot.connection {
        } else {
            carouselAutoSynced = false
        }
    }

    /// 把本地保存的轮播槽位依次推给圆屏；force 会在同步中重启一次任务。
    func syncCarouselToDisplay(force: Bool = false) {
        synchronizeDisplaySettings()
        if isSyncingCarousel {
            guard force else { return }
        }
        carouselSyncTask?.cancel()
        guard deviceReady, device.supportsCarousel else { return }
        carouselSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSyncingCarousel = true
            self.carouselSyncError = nil
            self.carouselSyncProgress = 0
            let transition = CarouselStore.transition.bleValue
            for slot in 0 ..< CarouselStore.count {
                guard !Task.isCancelled,
                      let info = CarouselStore.info(slot),
                      let frames = CarouselStore.frames(slot) else { continue }
                do {
                    try await withCheckedThrowingContinuation {
                        (cont: CheckedContinuation<Void, Error>) in
                        self.bluetooth.uploadCarouselAsset(
                            slot: slot,
                            kind: info.isVideo ? .video : .photo,
                            transition: transition,
                            frameCount: info.frameCount,
                            frameMs: info.frameMs,
                            data: frames,
                            progress: { [weak self] fraction in
                                Task { @MainActor [weak self] in
                                    self?.carouselSyncProgress =
                                        (Double(slot) + fraction) / Double(CarouselStore.count)
                                }
                            },
                            completion: { cont.resume(with: $0) }
                        )
                    }
                } catch is CancellationError {
                } catch BLECarouselError.cancelled {
                } catch {
                    if !Task.isCancelled {
                        self.carouselSyncError = error.localizedDescription
                    }
                }
            }
            self.isSyncingCarousel = false
            self.carouselSyncProgress = 0
        }
    }

    // 只推选中的图标组（不动表情）。
    func syncCustomIconsToDisplay() { syncCustomAssets(pushIcons: true, pushFaces: false) }

    // 只推 3 段表情视频（不动图标）。
    func syncCustomFacesToDisplay() { syncCustomAssets(pushIcons: false, pushFaces: true) }

    /// 图标与表情是两类资产、两个入口，各自单独推；圆屏那边分槽存放，互不覆盖。
    /// 图标组只在选中组里挑有内容的槽；表情推所有已上传的槽。
    private func syncCustomAssets(pushIcons: Bool, pushFaces: Bool) {
        synchronizeDisplaySettings()
        if isSyncingCustomAssets { return }
        guard deviceReady else { return }
        customAssetSyncTask?.cancel()
        customAssetSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSyncingCustomAssets = true
            self.customAssetSyncError = nil
            self.customAssetSyncProgress = 0

            let group = CustomAssetStore.selectedGroup
            // 每项：(category, group, slot, selected, frameCount, frameMs, data)
            struct Item {
                let category: MotoBLECustomAssetCategory
                let group: UInt8
                let slot: Int
                let selected: Bool
                let frameCount: Int
                let frameMs: UInt16
                let data: Data
            }
            var items: [Item] = []
            if pushIcons {
                for slot in 0 ..< CustomAssetStore.iconSlotCount {
                    guard CustomAssetStore.hasIcon(group: group, slot: slot),
                          let frames = CustomAssetStore.iconFrames(group: group, slot: slot),
                          frames.count >= CarouselStore.frameBytes else { continue }
                    items.append(Item(category: .iconGroup, group: UInt8(group),
                                      slot: slot, selected: true,
                                      frameCount: 1, frameMs: 0, data: frames))
                }
            }
            if pushFaces {
                for slot in 0 ..< CustomAssetStore.faceCount {
                    // facePushData 按 FaceInfo 裁到整帧、并卡在协议字节上限内：旧槽是
                    // 160×160 / 200×200，按 50 帧算是 2.56MB / 4MB，超过圆屏表情槽容量
                    // 1.64MB 会被整段拒收。
                    guard let info = CustomAssetStore.faceInfo(slot),
                          let frames = CustomAssetStore.facePushData(slot) else { continue }
                    items.append(Item(category: .faceVideo, group: 0, slot: slot,
                                      selected: true, frameCount: info.frameCount,
                                      frameMs: info.frameMs, data: frames))
                }
            }

            for (index, item) in items.enumerated() {
                guard !Task.isCancelled else { break }
                do {
                    try await withCheckedThrowingContinuation {
                        (cont: CheckedContinuation<Void, Error>) in
                        self.bluetooth.uploadCustomAsset(
                            category: item.category,
                            group: item.group,
                            slot: item.slot,
                            selected: item.selected,
                            frameCount: item.frameCount,
                            frameMs: item.frameMs,
                            data: item.data,
                            progress: { [weak self] fraction in
                                Task { @MainActor [weak self] in
                                    self?.customAssetSyncProgress =
                                        (Double(index) + fraction) / Double(max(items.count, 1))
                                }
                            },
                            completion: { cont.resume(with: $0) }
                        )
                    }
                } catch is CancellationError {
                } catch BLECustomAssetError.cancelled {
                } catch {
                    if !Task.isCancelled {
                        self.customAssetSyncError = error.localizedDescription
                    }
                }
            }
            self.isSyncingCustomAssets = false
            self.customAssetSyncProgress = 0
        }
    }

    func setDisplayBrightness(_ value: Int) {
        let value = min(100, max(1, value))
        guard value != displayBrightness else { return }
        displayBrightness = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.DisplayBrightness")
        synchronizeDisplaySettings()
    }

    // MARK: - 圆屏主题背景

    /// 连接建立后自动重推所有主题背景与配色；固件会把两者都落盘，重启后保留。
    private func handleThemeBackgroundConnection(_ snapshot: BLEDeviceSnapshot) {
        if case .connected = snapshot.connection, snapshot.supportsThemeBackground {
            guard !themeBackgroundAutoSynced else { return }
            // 有未确认的草稿时连上也不推：否则「改完没点确认」会被这次自动
            // 同步悄悄上屏，确认按钮就成了摆设。保持 flag 未置位，等确认后由
            // commitThemeEdits 显式推送（断连重连也不会漏推已确认的值）。
            guard !hasPendingThemeEdits else { return }
            themeBackgroundAutoSynced = true
            syncThemeBackgrounds()
            syncThemeStyles()
        } else if case .connected = snapshot.connection {
        } else {
            themeBackgroundAutoSynced = false
        }
    }

    /// 设置页摘要：有任一主题自定义过背景时显示「已自定义」。
    var themeBackgroundsSummary: String {
        let customized = ThemeBackgroundStore.themes.contains {
            (themeBackgroundOptions[$0]?.mode ?? .system) != .system
        }
        return customized ? "已自定义" : "跟随主题"
    }

    // MARK: - 主题编辑会话（12-25 需求 2：确认后才推送）

    /// 主题设置页里每次调节都带 `draft: true`：只写 UserDefaults + @Published，
    /// 不发蓝牙。原先「改一个推一个」在 ColorPicker 连续拖动时会把几十条
    /// ThemeStyle/背景包打进队列，圆屏一路闪，也看不出哪次才算数。现在统一由
    /// 页面底部的「确认并推送」调用 commitThemeEdits() 一次性上屏。
    /// 闸门不能挂在页面生命周期上：子菜单是 NavigationLink 推上去的，父页
    /// onDisappear 会在进子页时误触发，所以只认调用方显式传的 draft 标志。
    @Published private(set) var hasPendingThemeEdits = false
    /// 草稿期间点过「恢复默认」的主题，确认时补发带 reset 标志的那一条。
    private var pendingThemeResets: Set<Int> = []

    /// 「确认并推送」：把本地草稿一次性下发（配色 + 背景各一轮）。
    func commitThemeEdits(force: Bool = false) {
        guard hasPendingThemeEdits || force else { return }
        hasPendingThemeEdits = false
        let resets = pendingThemeResets
        pendingThemeResets.removeAll()
        pushThemeStyles(force: true)
        pushThemeBackgrounds(force: true)
        // 「恢复默认」必须带 reset 标志重发，否则固件只收到一份全 0 配色，
        // 不会把它自己的主题默认值复位。放在最后发，避免被前面那次重推盖掉。
        for theme in resets where ThemeStyleStore.themes.contains(theme) {
            sendThemeStyle(theme: theme,
                           values: themeStyleOptions[theme] ?? ThemeStyleValues(),
                           reset: true)
        }
    }

    func setThemeBackgroundMode(theme: Int, mode: ThemeBackgroundMode,
                                draft: Bool = false) {
        var option = themeBackgroundOptions[theme]
            ?? ThemeBackgroundOption(mode: .system,
                                     colorHex: ThemeBackgroundStore.defaultColor(for: theme))
        option.mode = mode
        ThemeBackgroundStore.saveOption(option, theme: theme)
        themeBackgroundOptions[theme] = option
        if mode != .photo {
            ThemeBackgroundStore.clearPhoto(theme: theme)
            themeBackgroundPreviews[theme] = nil
        }
        if draft {
            hasPendingThemeEdits = true
            return
        }
        pushThemeBackgrounds(force: true)
    }

    func setThemeBackgroundColor(theme: Int, hex: Int, draft: Bool = false) {
        var option = themeBackgroundOptions[theme]
            ?? ThemeBackgroundOption(mode: .color, colorHex: hex)
        option.colorHex = min(0xFF_FFFF, max(1, hex))
        if option.mode == .system { option.mode = .color }
        ThemeBackgroundStore.saveOption(option, theme: theme)
        themeBackgroundOptions[theme] = option
        if draft {
            hasPendingThemeEdits = true
            return
        }
        pushThemeBackgrounds(force: true)
    }

    /// 等比填满裁成 466x466 后转成小端 RGB565 存储，并立即下发。
    func setThemeBackgroundPhoto(theme: Int, image: UIImage, draft: Bool = false) {
        guard let data = ThemeBackgroundStore.rgb565(from: image) else {
            themeBackgroundSyncError = "照片处理失败，请换一张。"
            return
        }
        var option = themeBackgroundOptions[theme]
            ?? ThemeBackgroundOption(mode: .photo,
                                     colorHex: ThemeBackgroundStore.defaultColor(for: theme))
        option.mode = .photo
        ThemeBackgroundStore.saveOption(option, theme: theme)
        ThemeBackgroundStore.savePhoto(data, preview: image, theme: theme)
        themeBackgroundOptions[theme] = option
        themeBackgroundPreviews[theme] = ThemeBackgroundStore.preview(theme)
        if draft {
            hasPendingThemeEdits = true
            return
        }
        pushThemeBackgrounds(force: true)
    }

    /// 连接建立、时间设置变更等自动路径的入口：有未确认草稿时一律不推，
    /// 免得旁路把「还没点确认」的调色盘带上圆屏。
    func syncThemeBackgrounds(force: Bool = false) {
        guard !hasPendingThemeEdits else { return }
        pushThemeBackgrounds(force: force)
    }

    /// 把每个主题的默认/纯色/照片背景推给圆屏；照片按分块顺序上传。
    private func pushThemeBackgrounds(force: Bool) {
        if isSyncingThemeBackground {
            guard force else { return }
        }
        themeBackgroundSyncTask?.cancel()
        guard deviceReady, device.supportsThemeBackground else { return }
        themeBackgroundSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSyncingThemeBackground = true
            self.themeBackgroundSyncError = nil
            for theme in ThemeBackgroundStore.themes {
                guard !Task.isCancelled else { break }
                let option = self.themeBackgroundOptions[theme]
                    ?? ThemeBackgroundOption(mode: .system,
                                             colorHex: ThemeBackgroundStore.defaultColor(for: theme))
                let image = option.mode == .photo ? ThemeBackgroundStore.photo(theme) : nil
                if option.mode == .photo && image == nil { continue }
                do {
                    try await withCheckedThrowingContinuation {
                        (cont: CheckedContinuation<Void, Error>) in
                        self.bluetooth.uploadThemeBackground(
                            theme: theme,
                            mode: UInt8(option.mode.rawValue),
                            color: AppModel.rgb565(from: option.colorHex),
                            image: image,
                            progress: { _ in },
                            completion: { cont.resume(with: $0) }
                        )
                    }
                } catch is CancellationError {
                } catch BLEThemeBackgroundError.cancelled {
                } catch {
                    if !Task.isCancelled {
                        self.themeBackgroundSyncError = error.localizedDescription
                    }
                }
            }
            self.isSyncingThemeBackground = false
        }
    }

    // MARK: - 主题设置调色盘

    @Published private(set) var themeStyleOptions: [Int: ThemeStyleValues] =
        ThemeStyleStore.loadOptions()
    @Published private(set) var isSyncingThemeStyle = false

    /// 圆屏设置页主动改动后同步手机本地，不回发 BLE，避免双向回环。
    /// 路网/建筑/支路范围是全局地图显示设置，两份主题覆盖一起更新。
    private func applyDeviceMapStyle(_ mutate: (inout ThemeStyleValues) -> Void) {
        for theme in ThemeStyleStore.themes {
            var values = themeStyleOptions[theme]
                ?? ThemeStyleStore.defaultValues(for: theme)
            mutate(&values)
            values.followTheme = false
            ThemeStyleStore.save(values, theme: theme)
            themeStyleOptions[theme] = values
        }
    }

    /// 手机端独立「导航地图」设置：全局生效，推送到设备两份主题覆盖。
    func updateMapDisplay(_ mutate: (inout ThemeStyleValues) -> Void) {
        for theme in ThemeStyleStore.themes {
            var values = themeStyleOptions[theme]
                ?? ThemeStyleStore.defaultValues(for: theme)
            mutate(&values)
            values.followTheme = false
            ThemeStyleStore.save(values, theme: theme)
            themeStyleOptions[theme] = values
            // 配色整包一起发，主题页还没确认的草稿会跟着上屏；有草稿时只落
            // 本地，等「确认并推送」一起发。
            if !hasPendingThemeEdits {
                sendThemeStyle(theme: theme, values: values, reset: false)
            }
        }
    }

    func updateThemeStyle(theme: Int, draft: Bool = false,
                          _ mutate: (inout ThemeStyleValues) -> Void) {
        var values = themeStyleOptions[theme]
            ?? ThemeStyleStore.defaultValues(for: theme)
        mutate(&values)
        values.followTheme = false
        ThemeStyleStore.save(values, theme: theme)
        themeStyleOptions[theme] = values
        if draft {
            hasPendingThemeEdits = true
            return
        }
        sendThemeStyle(theme: theme, values: values, reset: false)
    }

    /// 一键恢复该主题默认：清掉全部颜色覆盖与边框，并让固件同步复位。
    func resetThemeStyle(theme: Int, draft: Bool = false) {
        let current = themeStyleOptions[theme] ?? ThemeStyleValues()
        var values = ThemeStyleValues()
        values.buildingsMode = current.buildingsMode
        values.mapMinimal = current.mapMinimal
        ThemeStyleStore.save(values, theme: theme)
        themeStyleOptions[theme] = values
        if draft {
            // reset 标志不能丢：固件收到一份全 0 配色并不会复位自己的主题默认，
            // 所以记下这个主题，等「确认并推送」时再补一条带 reset 的。
            pendingThemeResets.insert(theme)
            hasPendingThemeEdits = true
            return
        }
        sendThemeStyle(theme: theme, values: values, reset: true)
    }

    /// 自动重推入口（连接建立、时间设置变更）：有未确认草稿时不推。
    func syncThemeStyles(force: Bool = false) {
        guard !hasPendingThemeEdits else { return }
        pushThemeStyles(force: force)
    }

    /// 把每个主题的配色推一遍（固件已落盘，这是幂等重推）。
    private func pushThemeStyles(force: Bool) {
        if isSyncingThemeStyle, !force { return }
        guard deviceReady else { return }
        isSyncingThemeStyle = true
        for theme in ThemeStyleStore.themes {
            let values = themeStyleOptions[theme] ?? ThemeStyleValues()
            sendThemeStyle(theme: theme, values: values, reset: false)
        }
        isSyncingThemeStyle = false
    }

    private func sendThemeStyle(theme: Int, values: ThemeStyleValues, reset: Bool) {
        var values = values
        if !reset {
            // 12-20 时间设置为系统级：每次推送都用全局时间值，覆盖主题本地
            // 兼容字段；恢复默认(reset)时固件会保留当前全局时间配置。
            values.timeFormat = timeSettings.format
            values.timeSize = timeSettings.size
            values.timeColor = timeSettings.color
            let global = themeStyleOptions[displayTheme] ?? values
            values.buildingsMode = global.buildingsMode
            values.mapMinimal = global.mapMinimal
        }
        bluetooth.sendThemeStyle(theme: theme, reset: reset, values: values)
    }

    // MARK: - 车速页时间设置（12-20 起系统级，不属于任何主题）

    @Published private(set) var timeSettings = TimeSettingsStore.load()

    /// 更新车速页时间显示（格式/字号/颜色），保存并推送到圆屏。
    func updateTimeSettings(format: Int, size: Int, color: Int) {
        var settings = timeSettings
        settings.format = max(0, min(1, format))
        settings.size = max(0, min(200, size))
        settings.color = max(0, min(0xFFFFFF, color))
        TimeSettingsStore.save(settings)
        timeSettings = settings
        // 时间是系统级：把全部主题样式按新时间值重推一遍（幂等）。
        syncThemeStyles(force: true)
    }

    func setDisplayBootLogo(_ logo: Int) {
        let logo = min(5, max(0, logo))
        guard logo != displayBootLogo else { return }
        displayBootLogo = logo
        UserDefaults.standard.set(logo, forKey: "rounddisplay.DisplayBootLogo")
        synchronizeDisplaySettings()
    }

    /// 线值白名单：只放行 0 = 墨黑、20 = MotoNav（与固件
    /// `moto_nav_style_t` 对应）；其余线值（含已删除的 16/17/18/19/24 与未知值）
    /// 一律归到 0 = 墨黑，旧固件/App 写下的旧值也按墨黑显示与处理。
    private static func normalizedTheme(_ raw: Int) -> Int {
        switch raw {
        case 20: return 20
        default: return 0
        }
    }

    /// 主题名与线值一致：0 → 墨黑、20 → MotoNav。
    var displayThemeName: String {
        switch displayTheme {
        case 20: return "MotoNav"
        default: return "墨黑"
        }
    }

    var displaySupportsNotificationPage: Bool { false }
    // GTA 主题已下线，旧设备即使仍声明该能力也不再提供入口。
    var displaySupportsGtaTheme: Bool { false }

    /// 手机端通知链路自测：直接按协议发一条假消息，不经过越狱插件。
    func sendTestNotification() {
        let now = UInt32(Date().timeIntervalSince1970)
        forward(kind: .message, token: now, eventUnixS: now,
                app: "通知测试", title: "来自手机的测试消息",
                body: "圆屏能显示这张卡片，说明 App → 蓝牙 → 固件链路正常。",
                iconPNG: nil, iconCRC: 0, date: Date())
    }

    /// 模拟一通来电：响铃 → 通话中 → 通话结束。
    func sendTestIncomingCall() {
        let now = UInt32(Date().timeIntervalSince1970)
        forward(kind: .callRinging, token: now, eventUnixS: now,
                app: "电话", title: "来电", body: "",
                iconPNG: nil, iconCRC: 0, date: Date())
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.forward(kind: .callAnswered, token: now, eventUnixS: now,
                          app: "电话", title: "通话中", body: "",
                          iconPNG: nil, iconCRC: 0, date: Date())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            self?.forward(kind: .callEnded, token: now, eventUnixS: now,
                          app: "电话", title: "通话结束", body: "",
                          iconPNG: nil, iconCRC: 0, date: Date())
        }
    }

    /// 统一出口：直接经蓝牙发给圆屏。手机端不再留存消息记录。
    private func forward(kind: MotoBLENotificationKind, token: UInt32,
                         eventUnixS: UInt32, app: String, title: String,
                         body: String, iconPNG: Data?, iconCRC: UInt32,
                         date: Date) {
        bluetooth.sendPhoneNotification(
            kind: kind, token: token, eventUnixS: eventUnixS, app: app,
            title: title, body: body, iconPNG: iconPNG, iconCRC: iconCRC
        )
    }

    private func forward(_ event: PhoneNotificationEvent) {
        forward(kind: event.kind, token: event.token,
                eventUnixS: event.eventUnixS, app: event.app,
                title: event.title, body: event.body,
                iconPNG: event.iconPNG, iconCRC: event.iconCRC,
                date: event.receivedAt)
    }

    // MARK: - 高德导航投屏

    /// 数据断流后仍把圆屏撑在导航页的最长时间，超时补 inactive 交还页面。
    private static let mirrorReleaseSilenceSeconds = 70.0
    /// 用户亲手打开开关后，允许用「等待高德导航」占位帧确认监听生效的时长。
    private static let mirrorWelcomeHoldSeconds = 90.0

    /// 关闭投屏时用的空闲帧：圆屏收到后收起导航卡片，回到 App 内状态。
    private static let mirrorInactiveState = MirrorNavigationState(
        active: false,
        maneuver: "unknown",
        instruction: "",
        road: "",
        distanceM: 0,
        remainM: 0,
        remainS: 0,
        speedKPH: 0,
        headingDeg: 0,
        limitKPH: 0,
        exit: 0
    )

    /// 切换画面通道。圆屏固件同样分两种（BLE / Wi-Fi），切换后需要确认
    /// 圆屏刷的是对应固件，否则画面会停在最后一帧。
    func setWiFiMirrorEnabled(_ enabled: Bool) {
        guard enabled != wifiMirrorEnabled else { return }
        wifiMirrorEnabled = enabled
        bluetooth.setWiFiMirrorEnabled(enabled)
        // 投屏只在 Wi-Fi 通道可用：切回蓝牙时自动关掉，否则蓝牙带宽会被
        // 画面帧挤爆，连导航数据都送不出去。
        if !enabled, amapMirrorEnabled {
            setAmapMirrorEnabled(false)
        }
        if !enabled, bluetoothAmapNavigationEnabled {
            syncMirrorKeepAlive()
        }
        syncAmapMirrorToPlugin()
        wifiMirrorStatus = enabled ? "正在查找圆屏…" : "未启用"
        // 主屏小组件读这个标记显示当前通道。
        UserDefaults(suiteName: "group.org.example.motogps")?
            .set(enabled, forKey: "rounddisplay.channelWiFi")
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// 主屏小组件点「画面通道」：按当前状态反向切换。热点凭据沿用设置页
    /// 里保存的那份，没有凭据时只在界面上提示，不会静默失败。
    func toggleTransportFromWidget() {
        if wifiMirrorEnabled {
            switchTransportToBluetooth()
            return
        }
        let defaults = UserDefaults.standard
        let ssid = defaults.string(forKey: "rounddisplay.HotspotSSID") ?? ""
        let password = defaults.string(forKey: "rounddisplay.HotspotPassword") ?? ""
        guard !ssid.isEmpty, password.count >= 8 else {
            wifiMirrorStatus = "请先在设备页填写热点名称和密码"
            return
        }
        switchTransportToWiFi(ssid: ssid, password: password)
    }

    /// 把圆屏切到 Wi-Fi 通道：经蓝牙下发手机个人热点凭据，圆屏存进 NVS
    /// 后改写启动分区并重启到 Wi-Fi 固件，随后自动加入这个热点，画面走
    /// TCP。手机自己仍留在蜂窝网络，导航和其它联网都不受影响。
    func switchTransportToWiFi(ssid: String, password: String) {
        let trimmed = ssid.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            wifiMirrorStatus = "请先填写手机个人热点名称"
            return
        }
        guard password.count >= 8 else {
            wifiMirrorStatus = "热点密码至少 8 位"
            return
        }
        // 切换前必须先停画面流：投屏帧会把蓝牙带宽占满，切换指令排在后面
        // 永远发不出去，表现就是「点了切 Wi-Fi，圆屏毫无反应」。
        if amapMirrorEnabled {
            setAmapMirrorEnabled(false)
        }
        // 蓝牙结构化导航监听同样属于 BLE 通道，切到 Wi-Fi 后一并关掉。
        if bluetoothAmapNavigationEnabled {
            setBluetoothAmapNavigationEnabled(false)
        }
        UserDefaults.standard.set(trimmed, forKey: "rounddisplay.HotspotSSID")
        UserDefaults.standard.set(password, forKey: "rounddisplay.HotspotPassword")
        // iOS 不允许 App 静默开启个人热点，也打不开控制中心；这里让插件在
        // SpringBoard 里把控制中心拉下来，用户点一下「个人热点」即可广播。
        navFrameReceiver.broadcastControl(
            enabled: true, wifiHighQuality: true, openControlCenter: true
        )
        // 插件没装 / 没连上时退回系统热点设置页，避免点了切换毫无反应。
        if !mirrorPluginConnected,
           let url = URL(string: "App-Prefs:root=PersonalHotspot") {
            UIApplication.shared.open(url)
        }
        wifiMirrorStatus = "正在等蓝牙握手…"
        // 刚启动或刚重连时 BLE 还没完成握手（日志里握手要等上百秒才 ready），
        // 这时直接判定「不在链路」会让人以为蓝牙坏了。这里最多等 6 秒，
        // 握手一就绪就立刻下发切换指令。
        Task { @MainActor [weak self] in
            guard let self else { return }
            for attempt in 0 ..< 12 {
                if self.bluetooth.requestTransportMode(
                    wifi: true, ssid: trimmed, password: password
                ) {
                    self.setWiFiMirrorEnabled(true)
                    // 切 Wi-Fi 的目的就是投屏，顺手把高德投屏开关一起打开，
                    // 省掉用户切完通道再手动点一次。
                    self.setAmapMirrorEnabled(true)
                    self.wifiMirrorStatus =
                        "圆屏正在切到 Wi-Fi 通道，约 10 秒后画面回来…"
                    self.scheduleWiFiSwitchFallback()
                    return
                }
                if attempt == 0 {
                    self.wifiMirrorStatus = "正在等蓝牙握手…"
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            self.wifiMirrorStatus =
                "蓝牙尚未握手完成，请确认圆屏在蓝牙通道后重试"
        }
    }

    /// 12 秒后仍停在蓝牙会话上就回滚界面状态：说明圆屏根本没切过去（多为
    /// 另一个固件槽是空的）。
    private func scheduleWiFiSwitchFallback() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, self.wifiMirrorEnabled,
                  self.bluetooth.isBLEProtocolReady,
                  !self.bluetooth.isWiFiLinkConnected else { return }
            self.setWiFiMirrorEnabled(false)
            self.wifiMirrorStatus =
                "切换失败：圆屏仍在蓝牙通道，请确认已刷入整包固件（含 Wi-Fi 槽）"
        }
    }

    /// 切回蓝牙通道：Wi-Fi 链路上直接下发指令，圆屏重启回蓝牙固件；
    /// 圆屏本来就在蓝牙固件上时只把 App 侧的发送通道切回来。
    func switchTransportToBluetooth() {
        if bluetooth.requestBluetoothTransport() {
            wifiMirrorStatus = "圆屏正在切回蓝牙通道，约 10 秒后重连…"
            return
        }
        if bluetooth.requestTransportMode(wifi: false, ssid: "", password: "") {
            setWiFiMirrorEnabled(false)
            wifiMirrorStatus = "已切回蓝牙通道"
            return
        }
        wifiMirrorStatus = "圆屏当前既不在蓝牙也不在 Wi-Fi 链路上，请重启圆屏"
    }

    /// 启动期结束后：把缓冲的蓝牙快照一次性 commit 出去，之后回到正常
    /// 逐次派发模式。必须在首页 settle 之后再 commit，否则越狱机 +
    /// GeometryReader 组合会再次触发 UIKit recursive layout 风暴。
    private func commitWarmup() {
        warmupCommitted = true
        if let snapshot = pendingBluetoothSnapshot {
            pendingBluetoothSnapshot = nil
            commitBluetoothSnapshot(snapshot)
        }
        if let wifiStatus = pendingWiFiMirrorStatus {
            pendingWiFiMirrorStatus = nil
            wifiMirrorStatus = wifiStatus
        }
    }

    /// 正常派发蓝牙快照：每次 delegate 触发时直调。
    private func commitBluetoothSnapshot(_ snapshot: BLEDeviceSnapshot) {
        if device.connection != snapshot.connection {
            Diag.log("ble \(device.connection) -> \(snapshot.connection)")
        }
        if case .connected = device.connection, device.connection != snapshot.connection {
            surroundingMap.setBrowseFocus(nil)
        }
        device = snapshot
        handleCarouselConnection(snapshot)
        handleThemeBackgroundConnection(snapshot)
        handleWeatherConnection()
        handleLyricStyleConnection()
        syncMirrorKeepAlive()
    }

    private var isAmapNavigationListenerActive: Bool {
        amapMirrorEnabled || bluetoothAmapNavigationEnabled
    }

    /// 自动监听的保活生命周期。App 切到高德后必须继续跑，否则 TCP 监听和共享
    /// 偏好轮询都会停，圆屏的高德导航就断在半路——后台定位是唯一可靠的续命
    /// 手段（系统截屏、BLE 回调都撑不起持续转发）。所以条件 = 开关开着 +
    /// 圆屏真的连上：没连上时数据没地方送，不值得一直占着定位蓝点。
    /// 圆屏只是短暂掉线时不关：高德多半还在导航，重连后第一帧就能接上。
    private func syncMirrorKeepAlive() {
        // amapMirrorEnabled 单独算「链路可用」：Wi-Fi 投屏会话里 BLE 握手已完成
        // 但 isBLEProtocolReady 按通道返回 false，不能因此把保活停掉。
        let linkReady = bluetooth.isBLEProtocolReady || bluetooth.isWiFiLinkConnected || amapMirrorEnabled
        let wants = isAmapNavigationListenerActive && linkReady
        guard wants != mirrorKeepAliveActive else { return }
        mirrorKeepAliveActive = wants
        if wants {
            mirrorBackgroundLocation.start()
            startMirrorWatchdog()
        } else if !isAmapNavigationListenerActive {
            mirrorBackgroundLocation.stop()
            stopMirrorWatchdog()
            mirrorWelcomeHoldUntil = nil
        }
    }

    /// 蓝牙导航开关下的实时状态，用来区分「插件没数据」和「App 没监听」。
    var bluetoothAmapStatusText: String {
        if let last = mirrorLastEventAt {
            let seconds = max(0, Int(Date().timeIntervalSince(last)))
            if seconds < 5 { return "正在接收高德导航数据" }
            if seconds < 60 { return "\(seconds) 秒前收到高德导航数据" }
            return "\(seconds / 60) 分钟前收到高德导航数据"
        }
        if mirrorPluginConnected { return "插件已连接，等待高德开始导航" }
        if mirrorListenerReady { return "App 监听正常，等待插件上报（respring 后重启高德）" }
        return "App 监听未启动"
    }

    func setAmapMirrorEnabled(_ enabled: Bool) {
        // 高德投屏只在 Wi-Fi 通道可用：蓝牙链路约 50KB/s，塞不下画面帧，
        // 强开会把导航数据一起挤掉，所以这里直接拒绝。
        guard !enabled || wifiMirrorEnabled else { return }
        guard enabled != amapMirrorEnabled else { return }
        amapMirrorEnabled = enabled
        syncAmapMirrorToPlugin()
        synchronizeDisplaySettings()
        if enabled {
            mirrorWelcomeHoldUntil = Date().addingTimeInterval(Self.mirrorWelcomeHoldSeconds)
        } else {
            mirrorLastEventAt = nil
            mirrorLastActiveEvent = false
            mirrorPlaceholderShown = false
            bluetooth.stopLiveNavFrameMirror()
            if !isAmapNavigationListenerActive {
                bluetooth.sendMirrorNavigationState(Self.mirrorInactiveState)
            }
        }
        syncMirrorKeepAlive()
    }

    func setBluetoothAmapNavigationEnabled(_ enabled: Bool) {
        // 蓝牙结构化导航只在 BLE 通道有意义：Wi-Fi 固件不开 BLE，开了也送不到。
        guard !enabled || !wifiMirrorEnabled else { return }
        guard enabled != bluetoothAmapNavigationEnabled else { return }
        bluetoothAmapNavigationEnabled = enabled
        UserDefaults.standard.set(
            enabled, forKey: "rounddisplay.BluetoothAmapNavigation"
        )
        if enabled {
            naviMirror.start()
            mirrorWelcomeHoldUntil = Date().addingTimeInterval(Self.mirrorWelcomeHoldSeconds)
        } else if !isAmapNavigationListenerActive {
            mirrorLastEventAt = nil
            mirrorLastActiveEvent = false
            mirrorPlaceholderShown = false
            bluetooth.sendMirrorNavigationState(Self.mirrorInactiveState)
        }
        syncMirrorKeepAlive()
    }

    /// 把总开关写进插件可读的两个偏好通道；旧插件固定按 live 抓帧。
    private func syncAmapMirrorToPlugin() {
        let payload: [String: Any] = [
            "mode": "live",
            "enabled": amapMirrorEnabled,
        ]
        CFPreferencesSetValue(
            "mode" as CFString,
            "live" as CFString,
            Self.navModeDomain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
        CFPreferencesSetValue(
            "enabled" as CFString,
            (amapMirrorEnabled ? "1" : "0") as CFString,
            Self.navModeDomain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
        CFPreferencesAppSynchronize(Self.navModeDomain as CFString)
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: payload, format: .binary, options: 0
        ) {
            try? data.write(to: URL(fileURLWithPath: Self.navModePlistPath),
                             options: .atomic)
        }
        // 同步经回环 TCP 下发给插件：高德沙盒读不到跨域偏好，TCP 才可靠。
        navFrameReceiver.broadcastControl(
            enabled: amapMirrorEnabled,
            wifiHighQuality: wifiMirrorEnabled && bluetooth.isWiFiLinkConnected
        )
    }

    /// 插件事件 → BLE 投屏帧。active == false 也照发，圆屏才知道要回 idle。
    private func handleNaviMirrorEvent(_ event: NaviMirrorEvent) {
        // 投屏链路诊断：每 20 条记一次，避免刷爆诊断文件。
        Diag.mirrorEvents += 1
        if Diag.mirrorEvents % 20 == 1 {
            Diag.log("mnav #\(Diag.mirrorEvents) active=\(event.active) "
                + "man=\(event.maneuver) insLen=\(event.instruction.count) "
                + "roadLen=\(event.road.count)")
        }
        guard isAmapNavigationListenerActive else { return }
        mirrorLastEventAt = Date()
        mirrorLastActiveEvent = event.active
        // 插件自己会报 active=false，真实事件一进来占位帧就作废。
        mirrorPlaceholderShown = false
        if event.active { mirrorWelcomeHoldUntil = nil }
        bluetooth.sendMirrorNavigationState(
            MirrorNavigationState(
                active: event.active,
                maneuver: event.maneuver,
                instruction: event.instruction,
                road: event.road,
                distanceM: event.distanceM,
                remainM: event.remainM,
                remainS: event.remainS,
                // 插件从不填速度（Tweak 里没有 speed 字段），投屏时车速页会
                // 一直显示 0。插件给出有效值时以插件为准，否则用手机 GPS 的
                // 速度兜底——App 一直在跑定位，高德在后台时也有值。
                speedKPH: event.speedKPH > 0
                    ? event.speedKPH
                    : UInt32(clamping: Int((navigation.speedMPS * 3.6).rounded())),
                headingDeg: Double(event.headingDeg),
                limitKPH: event.limitKPH,
                exit: event.exit
            )
        )
    }

    private func startMirrorWatchdog() {
        guard mirrorWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkMirrorWatchdog() }
        }
        RunLoop.main.add(timer, forMode: .common)
        mirrorWatchdogTimer = timer
    }

    private func stopMirrorWatchdog() {
        mirrorWatchdogTimer?.invalidate()
        mirrorWatchdogTimer = nil
    }

    /// 高德被系统杀掉时插件来不及发 active=false，10 秒没有新事件就补一帧。
    /// 分两种情况：
    /// - 刚收到过 active 但数据断了：先用「等待高德导航」撑住导航页（多半是高德
    ///   被挂起、切回去就能续上），撑到 mirrorReleaseSilenceSeconds 仍无数据，
    ///   就补一帧 inactive 把圆屏交还给 App 内导航。
    /// - 根本没在导航：自动监听现在是默认开的，这时绝不能发占位帧，否则圆屏会
    ///   永远停在导航页。唯一例外是用户亲手打开开关后的 mirrorWelcomeHoldSeconds
    ///   窗口——那段时间占位帧是「监听已生效」的反馈。
    private func checkMirrorWatchdog() {
        guard isAmapNavigationListenerActive else { return }
        let silent = Date().timeIntervalSince(mirrorLastEventAt ?? .distantPast)
        guard silent > 10 else { return }
        let welcomeHeld = mirrorWelcomeHoldUntil.map { Date() < $0 } ?? false
        let holdNavPage = mirrorLastActiveEvent
            ? silent <= Self.mirrorReleaseSilenceSeconds
            : welcomeHeld
        if holdNavPage {
            guard Date().timeIntervalSince(mirrorAwaitingSentAt ?? .distantPast) > 8
            else { return }
            mirrorAwaitingSentAt = Date()
            mirrorPlaceholderShown = true
            bluetooth.sendMirrorNavigationState(MirrorNavigationState(
                active: true,
                maneuver: "continue",
                instruction: "等待高德导航",
                road: "",
                distanceM: 0,
                remainM: 0,
                remainS: 0,
                speedKPH: UInt32(clamping: Int((navigation.speedMPS * 3.6).rounded())),
                headingDeg: navigation.headingDeg,
                limitKPH: 0,
                exit: 0
            ))
            return
        }
        guard mirrorPlaceholderShown else { return }
        mirrorPlaceholderShown = false
        mirrorLastActiveEvent = false
        bluetooth.sendMirrorNavigationState(Self.mirrorInactiveState)
    }

    func setDisplayTheme(_ theme: Int) {
        let value = AppModel.normalizedTheme(theme)
        guard value != displayTheme else { return }
        displayTheme = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.DisplayTheme")
        synchronizeDisplaySettings()
    }

    /// 按卡片槽位切主题：0 → 墨黑、1 → MotoNav；越界落到墨黑。
    func setDisplayThemePair(_ pair: Int) {
        let slots = AppModel.displayThemeSlots
        setDisplayTheme(slots.indices.contains(pair) ? slots[pair] : 0)
    }

    // MARK: 夜间调暗

    var isNightTimeWindowActive: Bool {
        let now = Calendar.current.dateComponents(
            [.hour, .minute], from: Date()
        )
        let current = (now.hour ?? 0) * 60 + (now.minute ?? 0)
        if nightStartMinutes == nightEndMinutes { return false }
        return nightStartMinutes < nightEndMinutes
            ? current >= nightStartMinutes && current < nightEndMinutes
            : current >= nightStartMinutes || current < nightEndMinutes
    }

    var isNightWindowActive: Bool {
        nightDimEnabled && isNightTimeWindowActive
    }

    /// The brightness value that actually belongs on the wire right now.
    var effectiveDisplayBrightness: Int {
        isNightWindowActive ? nightBrightness : displayBrightness
    }

    func setNightDimEnabled(_ enabled: Bool) {
        nightDimEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "rounddisplay.NightDimEnabled")
        synchronizeDisplaySettings()
    }

    func setNightStartMinutes(_ minutes: Int) {
        nightStartMinutes = min(1_439, max(0, minutes))
        UserDefaults.standard.set(nightStartMinutes, forKey: "rounddisplay.NightStart")
        synchronizeDisplaySettings()
    }

    func setNightEndMinutes(_ minutes: Int) {
        nightEndMinutes = min(1_439, max(0, minutes))
        UserDefaults.standard.set(nightEndMinutes, forKey: "rounddisplay.NightEnd")
        synchronizeDisplaySettings()
    }

    func setNightBrightness(_ value: Int) {
        let value = min(100, max(1, value))
        guard value != nightBrightness else { return }
        nightBrightness = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.NightBrightness")
        synchronizeDisplaySettings()
    }

    private func startNightDimClock() {
        guard nightDimTimer == nil else { return }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshNightDim() }
        }
        RunLoop.main.add(timer, forMode: .common)
        nightDimTimer = timer
    }

    /// Re-pushes display settings when the night window state changed since
    /// the last wire update, so brightness and the selected night/day theme
    /// flip without user action.
    private func refreshNightDim() {
        guard nightDimEnabled else { return }
        synchronizeDisplaySettings()
    }

    func setSpeedShowThreshold(_ value: Int) {
        let value = min(199, max(1, value))
        guard value != speedShowThreshold else { return }
        speedShowThreshold = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.DisplaySpeedShow")
        synchronizeDisplaySettings()
    }

    func setSpeedColorThreshold(_ value: Int) {
        let value = min(199, max(1, value))
        guard value != speedColorThreshold else { return }
        speedColorThreshold = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.DisplaySpeedColorAt")
        synchronizeDisplaySettings()
    }

    func setSpeedColorHex(_ hex: Int) {
        let value = min(0xFF_FFFF, max(1, hex))
        guard value != speedColorHex else { return }
        speedColorHex = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.DisplaySpeedColor")
        synchronizeDisplaySettings()
    }

    func setNoticeHoldSeconds(_ value: Int) {
        let clamped = min(30, max(1, value))
        guard clamped != noticeHoldSeconds else { return }
        noticeHoldSeconds = clamped
        UserDefaults.standard.set(clamped, forKey: "rounddisplay.NoticeHoldSeconds")
        synchronizeDisplaySettings()
    }

    func setPageSwipeMode(_ mode: Int) {
        let value = min(1, max(0, mode))
        guard value != pageSwipeMode else { return }
        pageSwipeMode = value
        UserDefaults.standard.set(value, forKey: "rounddisplay.PageSwipeMode")
        synchronizeDisplaySettings()
    }

    /// 首页展示项里的「设置」开关：控制圆屏设置页是否进入页序。
    func setDisplaySettingsPageEnabled(_ enabled: Bool) {
        guard enabled != displaySettingsPageEnabled else { return }
        displaySettingsPageEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "rounddisplay.SettingsPageEnabled")
        synchronizeDisplaySettings()
    }

    /// 首页展示项里的「天气」开关。关掉也要真的下发一条：圆屏是按 WeatherInfo 里的
    /// page_enabled 决定天气页进不进页序，不发它上一页就一直留在屏上。
    func setWeatherPageEnabled(_ enabled: Bool) {
        guard enabled != weatherPageEnabled else { return }
        weatherPageEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "rounddisplay.WeatherPageEnabled")
        if enabled, weatherSnapshot == nil { refreshWeather() }
        pushWeather()
    }

    /// 圆屏没有天气源，靠手机补推：连上推一份缓存，之后每 15 分钟抓一次实况。
    private func startWeatherClock() {
        guard weatherTimer == nil else { return }
        let timer = Timer(timeInterval: WeatherService.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshWeather() }
        }
        RunLoop.main.add(timer, forMode: .common)
        weatherTimer = timer
    }

    /// 圆屏刚变成可用时推一次天气；缓存还新鲜就直接用缓存，免得白跑一次网络。
    private func handleWeatherConnection() {
        guard deviceReady else {
            weatherPushedForSession = false
            return
        }
        guard !weatherPushedForSession else { return }
        weatherPushedForSession = true
        if let snapshot = weatherSnapshot,
           snapshot.ageSeconds < Int(WeatherService.refreshInterval * 2) {
            pushWeather()
        } else {
            refreshWeather()
        }
    }

    /// 抓一次天气。定位优先用导航的实时定位，其次用搜索那份粗定位；两个都没有就催
    /// 一次定位、等下一个定时周期，绝不在这里干等。
    func refreshWeather() {
        guard weatherPageEnabled, let service = weatherService, !weatherFetching else { return }
        guard let point = liveFix ?? searchLocation.latestPoint else {
            searchLocation.refresh()
            return
        }
        weatherFetching = true
        Task { @MainActor [weak self] in
            let snapshot = try? await service.fetch(near: point)
            self?.weatherFetching = false
            guard let snapshot = snapshot else { return }
            self?.weatherSnapshot = snapshot
            self?.pushWeather()
        }
    }

    /// 下发天气快照。开关状态跟着一起走，圆屏据此把天气页加进或摘出页序。
    private func pushWeather() {
        guard let snapshot = weatherSnapshot else { return }
        bluetooth.sendWeather(snapshot, pageEnabled: weatherPageEnabled)
    }

    // MARK: - 车辆信息（OBD）

    /// 圆屏「车辆信息」页开关。
    ///
    /// 12-25（需求 2）起显隐统一由「首页展示项」的 displayPages.hidden 派生，
    /// 这里保留一个入口给旧调用点：内部转成 displayPages.hidden 的增删，
    /// 这样不会出现两个开关各说各话、圆屏和手机显示不一致的情况。
    func setObdRoundPageEnabled(_ enabled: Bool) {
        guard enabled != obdRoundPageEnabled else { return }
        obdStore.roundPageEnabled = enabled
        setDisplayPage(.vehicle, visible: enabled)
        pushObdToDisplay()
    }

    /// 12-25（需求 5）：圆屏「车辆信息」详情页显示哪些字段。
    @Published private(set) var obdFieldMask: UInt16 = OBDStore().fieldMask

    /// 设置圆屏车辆详情要显示的字段，立刻下发给圆屏。
    func setObdFieldMask(_ mask: UInt16) {
        guard mask != obdFieldMask else { return }
        obdFieldMask = mask
        obdStore.fieldMask = mask
        pushObdToDisplay()
    }

    /// 12-25（需求 5）：车辆档案 + 当前车速的摘要，给「首页展示项」行尾用。
    var vehicleRoundSummary: String {
        let profile = vehicleProfile
        var parts: [String] = []
        if !profile.brand.isEmpty { parts.append(profile.brand) }
        if !profile.model.isEmpty { parts.append(profile.model) }
        if let speed = obdInt("010D") {
            parts.append("\(speed) km/h")
        } else if obd.status.isReady {
            parts.append("已连接")
        }
        return parts.isEmpty ? "未连接" : parts.joined(separator: " · ")
    }

    /// 保存车辆档案（品牌 / 车型 / 年款 / 燃油类型 / VIN 等）。
    func updateVehicleProfile(_ profile: VehicleProfile) {
        vehicleProfile = profile
        obdStore.profile = profile
        pushObdToDisplay()
    }

    /// 把 OBD 盒协商出来的协议名 / 适配器版本回填进档案，不覆盖用户手填的其它项。
    func syncObdAdapterInfo() {
        var profile = vehicleProfile
        var changed = false
        if !obd.protocolName.isEmpty, profile.protocolName != obd.protocolName {
            profile.protocolName = obd.protocolName
            changed = true
        }
        if !obd.adapterVersion.isEmpty, profile.adapterVersion != obd.adapterVersion {
            profile.adapterVersion = obd.adapterVersion
            changed = true
        }
        if changed { updateVehicleProfile(profile) }
    }

    /// 读某个 PID 的数值；不支持或还没读到时返回 nil。
    private func obdValue(_ pid: String) -> Double? {
        guard let sample = obd.samples[pid], sample.supported,
              sample.value.isFinite else { return nil }
        return sample.value
    }

    private func obdInt(_ pid: String) -> Int? {
        guard let value = obdValue(pid) else { return nil }
        return Int(value.rounded())
    }

    /// 燃油密度（kg/L）：柴油比汽油重一点，换算瞬时油耗时不能混用。
    private var fuelDensityKgPerL: Double {
        let type = vehicleProfile.fuelType.lowercased()
        if type.contains("柴油") || type.contains("diesel") { return 0.832 }
        return 0.745
    }

    /// 瞬时油耗（L/h）：优先用 015E（ECU 直读的燃油速率，车厂已做过修正），
    /// 老车不支持时回退到空气流量（0110）换算。两个都没有时返回 0。
    var obdInstantFuelLph: Double {
        if let rate = obdValue("015E"), rate >= 0 { return rate }
        if let maf = obdValue("0110"), maf >= 0 {
            // 体积流量 L/h = MAF(g/s) × 3.6 ÷ 密度(kg/L)
            return maf * 3.6 / fuelDensityKgPerL
        }
        return 0
    }

    /// ISO 15031-6 燃油类型编码：0 汽油 / 1 柴油 / 2 乙醇 / 3 混动 / 4 电动。
    private var obdFuelTypeCode: UInt8 {
        let type = vehicleProfile.fuelType.lowercased()
        if type.contains("柴油") || type.contains("diesel") { return 1 }
        if type.contains("乙醇") || type.contains("ethanol") { return 2 }
        if type.contains("混动") || type.contains("hybrid") { return 3 }
        if type.contains("电") { return 4 }
        return 0
    }

    /// 组装当前 OBD 数据成圆屏快照。
    func obdRoundSnapshot() -> RoundObdSnapshot {
        var snapshot = RoundObdSnapshot()
        snapshot.connected = obd.status.isReady
        snapshot.rpm = obdInt("010C")
        snapshot.speedKph = obdInt("010D")
        snapshot.coolantC = obdInt("0105")
        snapshot.intakeC = obdInt("010F")
        snapshot.throttlePct = obdValue("0111")
        snapshot.loadPct = obdValue("0104")
        snapshot.mapKpa = obdInt("010B")
        snapshot.batteryV = obdValue("0142")
        snapshot.fuelPct = obdValue("012F")
        let lph = obdInstantFuelLph
        snapshot.fuelRateLph = lph > 0 ? lph : nil
        snapshot.ambientC = obdInt("0146")
        snapshot.odometerKm = obdInt("0131")
        snapshot.dtcCount = obd.dtcCodes.count
        // P 开头的是动力总成故障，亮灯只认这类；U/B/C 不点亮发动机故障灯。
        snapshot.mil = obd.dtcCodes.contains { $0.code.hasPrefix("P") }
        snapshot.fuelType = obdFuelTypeCode
        snapshot.tripKm = Int(fuelEconomy.tripDistanceKm.rounded())
        // 12-25（需求 5）：勾选的字段掩码跟着快照走，圆屏据此只画勾上的行。
        snapshot.fieldMask = obdFieldMask
        return snapshot
    }

    /// 下发车辆信息快照，开关状态跟着一起走。
    private func pushObdToDisplay() {
        bluetooth.sendObd(obdRoundSnapshot(), pageEnabled: obdRoundPageEnabled)
    }

    /// 车辆信息推送 + 油耗累计的秒级心跳。
    private func startObdClock() {
        guard obdTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tickObd() }
        }
        RunLoop.main.add(timer, forMode: .common)
        obdTimer = timer
    }

    /// 一秒一记：按空气流量积分油耗、按车速积分里程，顺手把快照推给圆屏。
    private func tickObd() {
        defer { pushObdToDisplay() }
        guard obd.status.isReady, let update = obd.lastUpdate else { return }
        let now = Date()
        // 数据超过 3 秒没更新就当它停了：停车后不能拿旧 MAF 继续加油耗。
        guard now.timeIntervalSince(update) < 3.0 else {
            obdLastIntegrate = now
            return
        }
        let previous = obdLastIntegrate ?? now
        let dt = min(3.0, max(0.0, now.timeIntervalSince(previous)))
        obdLastIntegrate = now
        guard dt > 0 else { return }

        var economy = fuelEconomy
        let lph = obdInstantFuelLph
        let speed = obdValue("010D") ?? 0
        let rpm = obdValue("010C") ?? 0
        let fuelLiters = lph * dt / 3600.0
        let distanceKm = speed * dt / 3600.0
        economy.tripFuelL += fuelLiters
        economy.tripDistanceKm += distanceKm
        economy.tripTimeS += dt
        economy.totalFuelL += fuelLiters
        economy.totalDistanceKm += distanceKm
        economy.lifetimeFuelL += fuelLiters
        economy.lifetimeDistanceKm += distanceKm
        // 车速为 0 且发动机在转 = 怠速，单独记一笔。
        if speed < 1.0, rpm > 0 {
            economy.idleFuelL += fuelLiters
            economy.idleTimeS += dt
        }
        economy.instantLph = lph
        economy.idleLph = economy.idleTimeS > 1
            ? economy.idleFuelL / economy.idleTimeS * 3600 : 0
        economy.tripL100km = economy.tripDistanceKm > 0.5
            ? economy.tripFuelL / economy.tripDistanceKm * 100 : 0
        economy.averageL100km = economy.totalDistanceKm > 0.5
            ? economy.totalFuelL / economy.totalDistanceKm * 100 : 0
        economy.lifetimeL100km = economy.lifetimeDistanceKm > 0.5
            ? economy.lifetimeFuelL / economy.lifetimeDistanceKm * 100 : 0
        economy.averageSpeedKph = economy.tripTimeS > 1
            ? economy.tripDistanceKm / (economy.tripTimeS / 3600) : 0
        fuelEconomy = economy
        obdStore.economy = economy
    }

    /// 歌词样式改动：先落盘再下发，设置页已经把连续拖动合并成一次写。
    func setLyricStyle(_ style: MotoLyricStyle) {
        let next = style.clamped
        guard next != lyricStyle else { return }
        lyricStyle = next
        LyricStyleStore.style = next
        bluetooth.sendLyricStyle(next)
    }

    /// 圆屏刚变成可用时补发一次样式：断连期间改的设置不会丢，连上就同步过去。
    private func handleLyricStyleConnection() {
        guard deviceReady else {
            lyricPushedForSession = false
            return
        }
        guard !lyricPushedForSession else { return }
        lyricPushedForSession = true
        bluetooth.sendLyricStyle(lyricStyle)
    }

    /// 导航方式的线路值：0 驾车 / 1 步行 / 2 骑行，需与固件 setting_id=7 保持一致。
    static func travelModeWireValue(_ mode: NavigationTravelMode) -> UInt8 {
        switch mode {
        case .driving: return 0
        case .walking: return 1
        case .bicycling: return 2
        }
    }

    static func travelMode(fromWire value: Int) -> NavigationTravelMode? {
        switch value {
        case 0: return .driving
        case 1: return .walking
        case 2: return .bicycling
        default: return nil
        }
    }

    private static func rgb565(from hex: Int) -> UInt16 {
        let r = UInt16((hex >> 16) & 0xFF) >> 3
        let g = UInt16((hex >> 8) & 0xFF) >> 2
        let b = UInt16(hex & 0xFF) >> 3
        return (r << 11) | (g << 5) | b
    }

    private func synchronizeDisplaySettings() {
        bluetooth.displayPageOrder = displayPages.packed
        bluetooth.updateDisplaySettings(
            brightness: UInt8(effectiveDisplayBrightness),
            order: displayPages.extendedOrder(),
            // nav_style 直接下发线值：0 = 墨黑、20 = MotoNav，
            // 与固件 moto_nav_style_t 对应；displayTheme 已经过白名单归一。
            navStyle: UInt8(displayTheme),
            bootLogo: UInt8(displayBootLogo),
            rotationTenths: 0,
            offsetX: 0,
            offsetY: 0,
            speedShowKph: UInt8(speedShowThreshold),
            speedColorKph: UInt8(speedColorThreshold),
            speedColor565: AppModel.rgb565(from: speedColorHex),
            noticeHoldSeconds: noticeHoldSeconds,
            amapMirrorEnabled: amapMirrorEnabled,
            pageSwipeMode: UInt8(pageSwipeMode),
            settingsPageEnabled: displaySettingsPageEnabled,
            travelMode: AppModel.travelModeWireValue(travelMode)
        )
    }

    func toggleDeviceConnection() {
        bluetooth.toggleConnection()
    }

    var canRebootDisplay: Bool {
        deviceReady && device.supportsDeviceReboot
    }

    /// Asks the round display to restart; it reconnects automatically.
    func rebootDisplay() {
        bluetooth.rebootDisplay()
    }

    private func resetZoneAverage() {
        zoneAvgDistanceM = 0
        zoneAvgSeconds = 0
        zoneAvgLastMs = 0
    }

    /// Builds the ZoneState frame for the demo zone: a time-weighted average
    /// speed accumulated while the zone is active plus progress from the
    /// rider-set zone distance sliders.
    private func pushDemoZoneState(for snapshot: MotoNavCoreSnapshot) {
        guard demoZoneEnabled, snapshot.stateName == "navigating" else {
            bluetooth.sendZoneState(active: false, avgKPH: 0, limitKPH: 0, progress: 0)
            resetZoneAverage()
            return
        }
        if zoneAvgLastMs > 0, snapshot.nowMs > zoneAvgLastMs {
            let deltaSeconds = Double(snapshot.nowMs - zoneAvgLastMs) / 1_000
            // A large gap means the ride restarted; keep the average sane.
            if deltaSeconds < 5 {
                zoneAvgSeconds += deltaSeconds
                zoneAvgDistanceM += snapshot.speedMPS * deltaSeconds
            }
        }
        zoneAvgLastMs = snapshot.nowMs
        let averageKPH = zoneAvgSeconds > 1
            ? zoneAvgDistanceM / zoneAvgSeconds * 3.6
            : snapshot.speedMPS * 3.6
        let total = max(1, demoZoneDistanceM)
        let remaining = min(max(0, demoZoneRemainingM), total)
        let progress = Int(((total - remaining) / total * 100).rounded())
        bluetooth.sendZoneState(
            active: true,
            avgKPH: UInt8(clamping: Int(averageKPH.rounded())),
            limitKPH: UInt8(clamping: Int(demoZoneLimitKPH.rounded())),
            progress: UInt8(clamping: progress)
        )
    }

    private func bind(_ runtime: SharedNavigationRuntime) {
        runtime.onFix = { [weak self] point in
            self?.liveFix = point
        }
        runtime.onSnapshot = { [weak self] snapshot in
            MainWatchdog.count(3) // 导航快照
            self?.navigation = snapshot
            if snapshot.stateName == "navigating" || snapshot.stateName == "arrived" {
                self?.navigationFailure = nil
            }
            if let self {
                self.bluetooth.navigationRoadNameFallback = self.roadNameFallback(for: snapshot)
            }
            self?.bluetooth.sendNavigationSnapshot(snapshot)
            // The demo ride has no AMap lane feed, so synthesize the junction
            // overlay from the same state the device renders. Real navigation
            // leaves guidance to the (future) lane data source.
            if self?.isDemoActive == true {
                self?.bluetooth.sendDemoAheadGuidance(for: snapshot)
            } else {
                self?.bluetooth.clearDemoAheadGuidance()
            }
            // 区间限速卡走独立的 ZoneState 消息；真实导航目前没有区间数据，
            // 显式发一帧 inactive，圆屏会把该位置让给当前路名。
            if self?.isDemoActive == true {
                self?.pushDemoZoneState(for: snapshot)
            } else {
                self?.bluetooth.sendZoneState(
                    active: false, avgKPH: 0, limitKPH: 0, progress: 0
                )
            }
            if snapshot.hasRouteView {
                self?.surroundingMap.update(
                    latitudeDeg: snapshot.routeViewOriginLatitudeDeg,
                    longitudeDeg: snapshot.routeViewOriginLongitudeDeg,
                    routePoints: snapshot.routeViewPoints.map {
                        OfflineMapPointE6(latitudeE6: Int32(($0.latitudeDeg * 1_000_000).rounded()),
                                          longitudeE6: Int32(($0.longitudeDeg * 1_000_000).rounded()))
                    }
                )
            } else if let self, let fix = self.liveFix {
                let gcj = ChinaCoordinateTransform.wgs84ToGCJ02(fix)
                self.surroundingMap.update(
                    latitudeDeg: gcj.latitudeDeg,
                    longitudeDeg: gcj.longitudeDeg
                )
            }
            self?.pushNavigationExtensions(for: snapshot)
        }
        runtime.onFailure = { [weak self] message in
            self?.navigationFailure = message
        }
    }

    /// AMap sometimes returns an empty `road_name` for a step. Fall back to the
    /// nearest named street in the bundled/offline scene so the round display
    /// keeps showing the road the rider is actually on.
    private func roadNameFallback(for snapshot: MotoNavCoreSnapshot) -> String? {
        guard snapshot.roadName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              snapshot.hasRouteView else { return nil }
        let latitude = snapshot.routeViewOriginLatitudeDeg
        let longitude = snapshot.routeViewOriginLongitudeDeg
        guard latitude.isFinite, longitude.isFinite,
              (-85.0 ... 85.0).contains(latitude), (-180.0 ... 180.0).contains(longitude)
        else { return nil }
        return surroundingMap.nearestRoadName(
            around: OfflineMapPointE6(latitudeE6: Int32((latitude * 1_000_000).rounded()),
                                      longitudeE6: Int32((longitude * 1_000_000).rounded()))
        )
    }

    /// 投影后的路线红绿灯（绝对路线偏移 + 绝对 GCJ-02），连同它所属路线的缓存键。
    /// OSM 给的是 WGS-84 点位、没有偏移，而 0x2B 要求两者，所以在这里一次性投影并
    /// 缓存：快照是 10 Hz 连续重发的，逐帧重算一条几百点的折线纯属浪费。
    private var projectedTrafficLights: (key: String, lights: [BLERouteLight])?

    /// 0x2A/0x2B/0x2C/0x2D 的取数与时机。四个发送器都按内容签名去重（见
    /// ESP32BLECentral 的 sent*Signature），所以这里可以每帧调用；能力位没协商下来时
    /// 发送器自己就会 return，未确认前不会往队列里塞任何扩展消息。
    private func pushNavigationExtensions(for snapshot: MotoNavCoreSnapshot) {
        guard let runtime, snapshot.hasRouteView, !snapshot.routeID.isEmpty,
              snapshot.routeGeneration != 0
        else { return }
        bluetooth.sendRouteCameras(
            routeID: snapshot.routeID,
            routeGeneration: snapshot.routeGeneration,
            cameras: runtime.activeRouteCameras
        )
        let ahead = projectedLights(snapshot, runtime)
        bluetooth.sendRouteLights(
            routeID: snapshot.routeID,
            routeGeneration: snapshot.routeGeneration,
            ahead: UInt16(clamping: ahead.count),
            lights: ahead
        )
        // ghost 只在同一导航会话内的重路由/换备选时才有；没有就发 clear 包，
        // 圆屏才会真的把上一条 ghost 摘掉（ble-navigation-v1.md:604-623）。
        bluetooth.sendGhostRoute(
            token: runtime.ghostToken,
            polyline: runtime.ghostPolyline ?? []
        )
        // 到达时刻：NavCore 只给剩余秒数，绝对钟点由手机时钟现算；手机钟没同步时
        // 算出来会低于协议下限，发送器会把它压成 0 让固件退回 remaining_duration_s。
        let remainingS = snapshot.remainingDurationS
        let arrival: UInt32 = remainingS > 0
            ? UInt32(clamping: Int(Date().timeIntervalSince1970.rounded()) + Int(remainingS))
            : 0
        bluetooth.sendNavExtras(
            routeID: snapshot.routeID,
            routeGeneration: snapshot.routeGeneration,
            arrivalUnixS: arrival,
            fasterMin: 0,  // 高德当前不给「更快路线省几分钟」的差值，如实发 0
            tripOn: true,
            progressOn: true,
            curveOn: false
        )
    }

    /// 把 OSM 的 WGS-84 灯位投到当前 GCJ-02 路线上，并按 `route_progress_m` 只保留
    /// 前方未通过的灯——固件行程行的灯数与雷达圈里的灯都取这一个数
    /// （ble-navigation-v1.md:578-586）。缓存键含路线与灯表长度，重路由自动失效。
    private func projectedLights(_ snapshot: MotoNavCoreSnapshot,
                                _ runtime: SharedNavigationRuntime) -> [BLERouteLight] {
        let polyline = runtime.activeRoutePolyline
        let key = "\(snapshot.routeID)|\(snapshot.routeGeneration)|"
            + "\(polyline.count)|\(routeTrafficLights.count)"
        let projected: [BLERouteLight]
        if let cached = projectedTrafficLights, cached.key == key {
            projected = cached.lights
        } else {
            let vertices = RoutePolylineGeometry.vertices(polyline)
            let cumulative = RoutePolylineGeometry.cumulative(vertices)
            let maximumSnapM = 60.0  // 与 RouteTrafficLightProvider 的吸附容差同源
            projected = routeTrafficLights.compactMap { light in
                let gcj = ChinaCoordinateTransform.wgs84ToGCJ02(light.location)
                guard let snapped = RoutePolylineGeometry.nearest(
                    RoutePolylineGeometry.Vertex(
                        latitudeDeg: gcj.latitudeDeg, longitudeDeg: gcj.longitudeDeg
                    ),
                    polyline: vertices,
                    cumulative: cumulative
                ), snapped.distanceM <= maximumSnapM else { return nil }
                return BLERouteLight(routeOffsetM: snapped.offsetM,
                                     latitudeDeg: gcj.latitudeDeg,
                                     longitudeDeg: gcj.longitudeDeg)
            }
            projectedTrafficLights = (key, projected)
        }
        guard snapshot.routeProgressM.isFinite else { return projected }
        return projected.filter { $0.routeOffsetM >= snapshot.routeProgressM }
    }

    private func beginRoutePreviewRequestIfPossible() {
        guard routePreviewTask == nil,
              isPlanningRoutePreview,
              let place = selectedPlace,
              let origin = searchLocation.latestPoint
        else { return }

        let placeIdentity = Self.placeIdentity(place)
        routePreviewRequestID &+= 1
        if routePreviewRequestID == 0 { routePreviewRequestID = 1 }
        let request = RouteRequest(
            requestID: routePreviewRequestID,
            origin: origin,
            destination: place.location,
            destinationPOIID: place.id.isEmpty ? nil : place.id
        )
        let routeProvider = liveRouteProvider
        let generation = routePreviewGeneration
        routePreviewTask = Task { @MainActor [weak self, routeProvider] in
            defer {
                // Swift 5.7 does not inherit actor isolation in `defer`, so the
                // cleanup hop is explicit for the iOS 16 sideload toolchain.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.routePreviewGeneration == generation {
                        self.routePreviewTask = nil
                    }
                }
            }
            do {
                let routes = try await routeProvider.routeOptions(for: request)
                try Task.checkCancellation()
                guard let self,
                      let currentPlace = self.selectedPlace,
                      Self.placeIdentity(currentPlace) == placeIdentity
                else { return }
                let candidates = routes.enumerated().map {
                    RoutePreviewCandidate(ordinal: $0.offset, route: $0.element)
                }
                guard let first = candidates.first else {
                    self.failRoutePreview("高德没有返回可用路线，请稍后重试")
                    return
                }
                self.routePreviewCandidates = candidates
                self.selectedRoutePreviewID = first.id
                self.routePreviewOrigin = origin
                self.routePreviewFailure = nil
                self.isPlanningRoutePreview = false
                self.loadTrafficLights(for: first.route)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                if let failure = error as? AmapDirectError {
                    self.failRoutePreview(failure.localizedDescription)
                } else {
                    // 以前一律说「检查网络」，解码类失败（例如某个字段类型变了）
                    // 也会被误判成断网，把真实原因带上才好排查。
                    let reason = error.localizedDescription
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    self.failRoutePreview(reason.isEmpty
                        ? "路线规划失败，请检查网络后重试"
                        : "路线规划失败：\(reason)")
                }
            }
        }
    }

    private func failRoutePreview(_ message: String) {
        routePreviewTask?.cancel()
        routePreviewTask = nil
        routePreviewCandidates = []
        selectedRoutePreviewID = nil
        routePreviewOrigin = nil
        isPlanningRoutePreview = false
        routePreviewFailure = message
        loadTrafficLights(for: nil)
    }

    private func clearRoutePreviewState() {
        routePreviewGeneration &+= 1
        routePreviewTask?.cancel()
        routePreviewTask = nil
        routePreviewCandidates = []
        selectedRoutePreviewID = nil
        routePreviewOrigin = nil
        isPlanningRoutePreview = false
        routePreviewFailure = nil
        loadTrafficLights(for: nil)
    }

    /// Traffic-light positions are fetched separately from OSM; AMap only
    /// returns a count for the whole route.
    private func loadTrafficLights(for route: RoutePlan?) {
        trafficLightTask?.cancel()
        trafficLightTask = nil
        // 灯表变了，按灯表长度缓存的投影结果必须一起作废，否则 0x2B 会拿旧偏移。
        projectedTrafficLights = nil
        guard let route else {
            trafficLightKey = nil
            routeTrafficLights = []
            return
        }
        let key = trafficLightProvider.routeKey(route.polyline)
        trafficLightKey = key
        if let cached = trafficLightProvider.cached(for: key) {
            routeTrafficLights = cached
            return
        }
        routeTrafficLights = []
        trafficLightTask = Task { @MainActor [weak self, provider = trafficLightProvider] in
            let lights = await provider.fetch(route: route.polyline)
            guard !Task.isCancelled,
                  let self,
                  self.trafficLightKey == key
            else { return }
            self.routeTrafficLights = lights
        }
    }

    private func schedulePlaceSearch(query: String, delay: Duration) {
        placeSearchTask?.cancel()
        placeSearchFailure = nil

        guard !isUpdatingGateway, hasAmapKey else {
            placeResults = []
            isSearchingPlaces = false
            if query.count >= 2 { placeSearchFailure = "请先在设置中填写高德 Web 服务 Key" }
            return
        }
        guard query.count >= 2 else {
            placeResults = []
            isSearchingPlaces = false
            return
        }
        guard selectedPlace?.name != query else {
            placeResults = []
            isSearchingPlaces = false
            return
        }

        // Never leave a previous query tappable while the next request is in
        // flight; selecting stale rows can start navigation to the wrong POI.
        placeResults = []
        isSearchingPlaces = true
        placeSearchTask = Task { @MainActor [weak self] in
            do {
                if delay != .zero {
                    try await Task.sleep(for: delay)
                }
                guard let self else { return }
                let places = try await self.placeProvider.search(
                    keywords: query,
                    near: self.searchLocation.latestPoint
                )
                try Task.checkCancellation()
                guard self.destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                    return
                }
                self.placeResults = Self.deduplicated(places)
                self.isSearchingPlaces = false
                self.placeSearchFailure = self.placeResults.isEmpty
                    ? "没有找到，试试输入更完整的地点名"
                    : nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.placeResults = []
                self.isSearchingPlaces = false
                if let failure = error as? AmapDirectError {
                    self.placeSearchFailure = failure.localizedDescription
                } else {
                    self.placeSearchFailure = "地点搜索失败，请检查网络后重试"
                }
            }
        }
    }

    private func remember(_ place: PlaceSearchResult) {
        let key = Self.placeIdentity(place)
        recentPlaces.removeAll { Self.placeIdentity($0) == key }
        // Distance belongs to one location fix, not to the place itself. Keep
        // the exact destination but do not show a stale distance after the
        // rider moves or relaunches the app.
        recentPlaces.insert(
            PlaceSearchResult(
                id: place.id,
                name: place.name,
                address: place.address,
                city: place.city,
                district: place.district,
                displayArea: place.displayArea,
                location: place.location,
                distanceM: nil
            ),
            at: 0
        )
        if recentPlaces.count > 8 {
            recentPlaces.removeLast(recentPlaces.count - 8)
        }
        if let data = try? JSONEncoder().encode(recentPlaces) {
            UserDefaults.standard.set(data, forKey: Self.recentPlacesKey)
            Self.recentDefaults.set(data, forKey: Self.recentPlacesKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// App group shared with the home-screen widget. Falls back silently when
    /// the container is unavailable (for example without a provisioning profile).
    private static var recentDefaults: UserDefaults {
        UserDefaults(suiteName: "group.org.example.motogps") ?? .standard
    }

    private static func loadRecentPlaces() -> [PlaceSearchResult] {
        let candidates = [recentDefaults, UserDefaults.standard]
        for defaults in candidates {
            guard let data = defaults.data(forKey: recentPlacesKey),
                  let places = try? JSONDecoder().decode([PlaceSearchResult].self, from: data)
            else { continue }
            return Array(deduplicated(places).prefix(8))
        }
        return []
    }

    private static func deduplicated(_ places: [PlaceSearchResult]) -> [PlaceSearchResult] {
        var seen = Set<String>()
        return places.filter { seen.insert(placeIdentity($0)).inserted }
    }

    private static func placeIdentity(_ place: PlaceSearchResult) -> String {
        if !place.id.isEmpty { return "id:\(place.id)" }
        return "geo:\(place.name)|\(place.location.longitudeDeg)|\(place.location.latitudeDeg)"
    }

    private func formatDistance(_ meters: Double) -> String {
        guard meters.isFinite, meters > 0 else { return "--" }
        return meters >= 1_000
            ? String(format: "%.1f km", meters / 1_000)
            : "\(Int(meters.rounded())) m"
    }

    private func formatDuration(_ seconds: Int) -> String {
        guard seconds > 0 else { return "--" }
        let minutes = max(1, Int(round(Double(seconds) / 60)))
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }
}

#if DEBUG
extension AppModel {
    /// Deterministic state for offline UI screenshots. Never persisted, never
    /// contacts a service. `--moto-ui-fixture` fills recent places;
    /// `--moto-ui-fixture-route` also opens the route preview on the checked-in
    /// OpenStreetMap demo route.
    fileprivate func loadDesignFixtureIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--moto-ui-fixture") || arguments.contains("--moto-ui-fixture-route") else { return }
        let destination = PlaceSearchResult(
            id: XianDemoFixture.destinationPOIID,
            name: "贞观路 · 凤城九路",
            address: "贞观路",
            city: "西安市",
            district: "未央区",
            displayArea: "西安市 · 未央区",
            location: XianDemoFixture.requestedDestinationWGS84,
            distanceM: nil
        )
        func place(_ name: String, _ address: String, _ district: String, _ lon: Double, _ lat: Double) -> PlaceSearchResult {
            PlaceSearchResult(
                id: "", name: name, address: address, city: "西安市", district: district,
                displayArea: "西安市 · \(district)",
                location: WGS84Point(longitudeDeg: lon, latitudeDeg: lat), distanceM: nil
            )
        }
        recentPlaces = [
            destination,
            place("西安钟楼", "北大街", "碑林区", 108.9423772, 34.3431203),
            place("大雁塔", "雁塔南路", "雁塔区", 108.9596725, 34.2203359),
            place("西安北站", "文景路", "未央区", 108.9353427, 34.3782038),
        ]
        guard arguments.contains("--moto-ui-fixture-route") else { return }
        selectedPlace = destination
        destinationQuery = destination.name
        let route = DemoNavigationRouteProvider.designFixtureRoute()
        routePreviewCandidates = [RoutePreviewCandidate(ordinal: 0, route: route)]
        selectedRoutePreviewID = routePreviewCandidates.first?.id
        routePreviewOrigin = XianDemoFixture.requestedOriginWGS84
        isPlanningRoutePreview = false
    }
}
#endif

private enum AmapKeySettingsError: LocalizedError {
    case navigationActive
    var errorDescription: String? { "请先结束导航，再更换高德 Key。" }
}

// MARK: - 现场诊断

/// 轻量落盘诊断：App 崩溃或被系统杀掉后仍能留下最后的运行状态，用于定位
/// 「切到高德后 App 重开」这类在分析数据里查不到崩溃日志的问题。
/// 文件：App 沙盒 Documents/motogps_diag.log（Filza 可直接打开）。
enum Diag {
    /// 诊断文件路径：Documents 目录对 Filza 可见。
    static let path: String = {
        let dir = NSSearchPathForDirectoriesInDomains(
            .documentDirectory, .userDomainMask, true
        ).first ?? NSTemporaryDirectory()
        return (dir as NSString).appendingPathComponent("motogps_diag.log")
    }()

    private static let queue = DispatchQueue(label: "motogps.diag")
    /// 累计收到的投屏事件条数（诊断节流用）。
    static var mirrorEvents = 0
    /// 超过这个大小就整体清空重写，避免长期运行把沙盒撑大。
    private static let maxBytes = 512 * 1024

    /// 追加一行带时间戳/进程号的日志（异步，不阻塞调用线程）。
    static func log(_ message: String) {
        let line = String(
            format: "%.1f pid=%d %@\n",
            Date().timeIntervalSince1970, getpid(), message
        )
        queue.async {
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: path),
               let size = attrs[.size] as? Int, size > maxBytes {
                try? "".write(toFile: path, atomically: false,
                              encoding: .utf8)
            }
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                handle.closeFile()
            } else {
                try? line.write(toFile: path, atomically: false,
                                encoding: .utf8)
            }
        }
    }

    /// 当前进程常驻内存（MB），后台被系统回收前看它是否持续上涨。
    static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO),
                          $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / 1024.0 / 1024.0
    }

    private static var started = false

    /// 安装崩溃捕获 + 生命周期 + 内存采样。只执行一次。
    static func start(context: String) {
        guard !started else { return }
        started = true
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        log("=== launch \(context) build=\(version).\(build) uid=\(getpid()) mem=\(String(format: "%.1f", residentMB()))MB safe=\(DiagFlags.summary())")

        NSSetUncaughtExceptionHandler(diagUncaughtExceptionHandler)
        // Swift 的 fatalError / 强解包 nil 走的是信号而不是 ObjC 异常，
        // 且越狱机 ReportCrash 常被关掉、不生成 .ips，必须自己记。
        for sig in [SIGABRT, SIGTRAP, SIGSEGV, SIGBUS, SIGILL, SIGFPE] {
            signal(sig, diagSignalHandler)
        }

        // 枚举全部已加载镜像：这台越狱机上的插件若注入了本 App，会在这里
        // 现形——主线程冻结的嫌疑之一就是注入代码在主线程上做手脚。
        let imageCount = _dyld_image_count()
        log("dyld images=\(imageCount)")
        if imageCount > 0 {
            for index in 0 ..< min(imageCount, UInt32(600)) {
                if let name = _dyld_get_image_name(index) {
                    // base 是该镜像加载后的起始地址：看门狗 MAIN STALLED 的
                    // nearimg=编号 直接对应这里的编号，PC 落在 base 与下一个
                    // 镜像 base 之间即为所在框架。
                    let header = UInt64(UInt(bitPattern: _dyld_get_image_header(index)))
                    let baseText = header != 0 ? String(format: " base=%llx", header) : ""
                    log("dyld [\(index)]\(baseText) \(String(cString: name))")
                }
            }
        }

        let center = NotificationCenter.default
        let events: [(String, Notification.Name)] = [
            ("didEnterBackground", UIApplication.didEnterBackgroundNotification),
            ("willEnterForeground", UIApplication.willEnterForegroundNotification),
            ("didBecomeActive", UIApplication.didBecomeActiveNotification),
            ("willResignActive", UIApplication.willResignActiveNotification),
            ("didReceiveMemoryWarning",
             UIApplication.didReceiveMemoryWarningNotification),
            ("willTerminate", UIApplication.willTerminateNotification),
        ]
        for (name, notification) in events {
            center.addObserver(forName: notification, object: nil,
                               queue: .main) { _ in
                log("lifecycle \(name) mem=\(String(format: "%.1f", residentMB()))MB")
            }
        }

        // 每 5s 采样内存与蓝牙连接状态，顺便当存活心跳：日志里没有 tick 就说明
        // 进程几秒内就被杀掉了。
        let timer = Timer(timeInterval: 5, repeats: true) { _ in
            MainWatchdog.count(0) // 心跳
            log("tick mem=\(String(format: "%.1f", residentMB()))MB")
        }
        RunLoop.main.add(timer, forMode: .common)
    }
}

/// 离线诊断开关：沙盒 Documents 下存在 `off_<名字>` 空文件，就关掉对应子系统。
/// 越狱机没有数据线，用「文件」App / Filza 在 App 的 Documents 里新建一个空
/// 文件即可切换，不必重装一次 App，一轮安装就能做完整个排除法。
/// 可用名字：ble（蓝牙）、media（Apple Music）、camera（运动相机）、
/// preview（圆屏预览画面）、anim（界面动画）。
enum DiagFlags {
    static let documentsDirectory: String = {
        NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)
            .first ?? NSTemporaryDirectory()
    }()

    /// 174 修复：开关只在首次访问时读一次盘并缓存。
    /// 原来 `isOff` 每次调用都做 `FileManager.fileExists`，而 HomeScreen 和
    /// LiveDeviceStage 是在 **body 里**调它的——SwiftUI 每次重算视图都要在
    /// 主线程上做一次文件系统调用。越狱机上 564 个镜像、文件系统被插件挂钩，
    /// 这个调用会把一次 AttributeGraph 更新拖成无限递归（卡死栈里反复出现
    /// 同一组 SwiftUI 帧）。视图 body 里绝不允许再碰文件系统。
    private static let cached: Set<String> = {
        let names = ["ble", "media", "camera", "preview", "anim"]
        let manager = FileManager.default
        return Set(names.filter {
            manager.fileExists(
                atPath: (documentsDirectory as NSString).appendingPathComponent("off_\($0)")
            )
        })
    }()

    static func isOff(_ name: String) -> Bool { cached.contains(name) }

    static func summary() -> String {
        cached.isEmpty ? "none" : cached.sorted().joined(separator: ",")
    }
}

/// 未捕获 ObjC 异常的落盘处理。必须是全局函数：Swift 闭包若捕获上下文
/// 就无法转换成 NSSetUncaughtExceptionHandler 需要的 C 函数指针。
private func diagUncaughtExceptionHandler(_ exception: NSException) {
    let stacks = exception.callStackSymbols.prefix(14).joined(separator: " | ")
    Diag.log("UNCAUGHT \(exception.name.rawValue): "
        + "\(exception.reason ?? "nil") :: \(stacks)")
}

/// 崩溃信号的裸 fd 路径。信号处理里不能做内存分配/加锁，只能直接 write。
/// internal：看门狗的守卫信号处理函数（ESP32BLECentral.swift）也要用。
let diagLogCString: UnsafeMutablePointer<CChar> = strdup(Diag.path)!

/// execinfo 的 backtrace 没有 Swift 声明，按 C 符号直接绑定。
@_silgen_name("backtrace")
private func diagBacktrace(
    _ buffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>?, _ size: Int32
) -> Int32

/// C 的 open 在 Swift 里是可变参数、不可直接用，这里绑定三参版本。
@_silgen_name("open")
func diagOpen(
    _ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: UInt16
) -> Int32

/// dladdr 的 C 绑定：崩溃处理里查本二进制的加载基址，Mac 上 atos -l 才能
/// 精确符号化（没有基址，地址只能瞎猜，之前两轮就是这么浪费的）。
@_silgen_name("dladdr")
private func diagDladdr(
    _ address: UnsafeRawPointer?, _ info: UnsafeMutablePointer<Dl_info>?
) -> Int32

/// 崩溃处理防重入：第一次处理过程中若再次崩溃，直接走默认处理，避免递归。
private var diagSignalHandling = false

/// 记录崩溃信号、二进制基址与调用地址（不做符号化，地址 + 基址对照 dSYM）。
private func diagSignalHandler(_ sig: Int32) {
    if diagSignalHandling {
        signal(sig, SIG_DFL)
        raise(sig)
        return
    }
    diagSignalHandling = true
    let fd = diagOpen(diagLogCString, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    if fd >= 0 {
        var info = Dl_info()
        var base: UInt64 = 0
        if diagDladdr(
            UnsafeRawPointer(bitPattern: UInt(bitPattern: #dsohandle)), &info
        ) != 0, let fbase = info.dli_fbase {
            base = UInt64(UInt(bitPattern: fbase))
        }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 32)
        let count = diagBacktrace(&frames, 32)
        var text = String(format: "SIGNAL %d base=%llx frames=%d", sig, base, count)
        for index in 0 ..< Int(count) {
            if let frame = frames[index] {
                // 返回地址带 PAC 高位时先抹掉，否则符号化会错位。
                let address = UInt64(UInt(bitPattern: frame)) & 0x0000_0FFF_FFFF_FFFF
                text += String(format: " 0x%llx", address)
            }
        }
        text += "\n"
        _ = text.withCString { write(fd, $0, Int(strlen($0))) }
        Darwin.close(fd)
    }
    diagSignalHandling = false
    signal(sig, SIG_DFL)
    raise(sig)
}
