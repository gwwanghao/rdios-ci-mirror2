import CoreLocation
import Foundation
import Network

/// 一条来自越狱插件的通知事件。
struct PhoneNotificationEvent {
    let kind: MotoBLENotificationKind
    let token: UInt32
    let eventUnixS: UInt32
    let app: String
    let title: String
    let body: String
    /// 插件附带的应用图标 PNG（仅图标变化时携带）。
    var iconPNG: Data?
    /// 插件为该应用图标计算的 CRC32，用于 App 侧缓存命中。没带 PNG 时
    /// App 用自己的持久图标库补上，见 NoticeIconLibrary。
    var iconCRC: UInt32 = 0
    /// App 读到该事件的时间，用于「最近消息」列表排序。
    var receivedAt: Date = Date()
}

/// 监听 SpringBoard 插件发来的系统通知/来电事件。
///
/// 插件每条事件走两条通道：CFMessagePort（直连，部分系统受限不可用）和
/// 池文件（4 字节小端长度 + 二进制 plist 追加写入）。池文件优先放在 App
/// 自己的 Documents 下，沙盒也能读取；旧版插件的公共路径保留兼容读取。
/// 写入后插件发 Darwin 通知，这里收到立即读取，同时保留低频轮询兜底。
final class PhoneNotificationBridge {
    static let portName = "org.example.motogps.notifybridge"
    static let darwinEvent = "org.example.motogps.notify.spool"
    static let legacySpoolPath = "/var/mobile/Documents/MotoNotifyBridge.spool"

    var onNotification: ((PhoneNotificationEvent) -> Void)?

    private var port: CFMessagePort?
    private var source: CFRunLoopSource?
    private var spoolTimer: Timer?
    private var started = false
    /// 两条通道可能先后送达同一条；键包含 kind，避免把来电的接通/挂断
    /// 误当成响铃的重复事件丢掉。
    private var recentEventKeys: [String] = []

    private var spoolPaths: [String] {
        var paths: [String] = []
        if let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first {
            paths.append(documents.appendingPathComponent(
                "MotoNotifyBridge.spool"
            ).path)
        }
        paths.append(Self.legacySpoolPath)
        return paths
    }

    func start() {
        guard !started else { return }
        started = true
        var context = CFMessagePortContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        port = CFMessagePortCreateLocal(
            kCFAllocatorDefault,
            Self.portName as CFString,
            Self.callback,
            &context,
            nil
        )
        if let port {
            source = CFMessagePortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            if let source {
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            }
        }
        MotoDarwinNotificationBridge.start(withName: Self.darwinEvent) {
            [weak self] in
            self?.drainSpoolFiles()
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.drainSpoolFiles()
        }
        RunLoop.main.add(timer, forMode: .common)
        spoolTimer = timer
    }

    deinit {
        spoolTimer?.invalidate()
        MotoDarwinNotificationBridge.stop()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMessagePortInvalidate(port) }
    }

    private static let callback: CFMessagePortCallBack = { _, _, data, info in
        if let info, let data {
            let bridge = Unmanaged<PhoneNotificationBridge>
                .fromOpaque(info)
                .takeUnretainedValue()
            bridge.handle(data as Data)
        }
        return nil
    }

    private func drainSpoolFiles() {
        for path in spoolPaths {
            drainSpoolFile(at: path)
        }
    }

    /// 先把池文件原子改名再读取，避免「读完清空」与插件追加之间丢事件。
    /// 插件下次以追加模式打开时会自动创建新池文件。
    private func drainSpoolFile(at path: String) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: path) else { return }
        let readingPath = path + ".reading"
        try? manager.removeItem(atPath: readingPath)
        do {
            try manager.moveItem(atPath: path, toPath: readingPath)
        } catch {
            return
        }
        defer { try? manager.removeItem(atPath: readingPath) }
        guard let raw = manager.contents(atPath: readingPath), !raw.isEmpty else {
            return
        }
        var offset = 0
        let bytes = [UInt8](raw)
        while offset + 4 <= bytes.count {
            let length = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
            guard length > 0, offset + 4 + length <= bytes.count else { break }
            defer { offset += 4 + length }
            if let event = Self.parse(Data(bytes[(offset + 4)..<(offset + 4 + length)])) {
                handle(event)
            }
        }
    }

    private static func parse(_ data: Data) -> PhoneNotificationEvent? {
        guard
            let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
            ),
            let dictionary = plist as? [String: Any]
        else { return nil }
        let rawKind = (dictionary["kind"] as? NSNumber)?.intValue ?? 0
        guard let kind = MotoBLENotificationKind(rawValue: UInt8(clamping: rawKind)) else {
            return nil
        }
        var event = PhoneNotificationEvent(
            kind: kind,
            token: (dictionary["token"] as? NSNumber)?.uint32Value ?? 0,
            eventUnixS: (dictionary["unix"] as? NSNumber)?.uint32Value ?? 0,
            app: dictionary["app"] as? String ?? "",
            title: dictionary["title"] as? String ?? "",
            body: dictionary["body"] as? String ?? ""
        )
        event.iconPNG = dictionary["icon"] as? Data
        event.iconCRC = (dictionary["icon_crc"] as? NSNumber)?.uint32Value ?? 0
        return event
    }

    private func handle(_ data: Data) {
        guard let event = Self.parse(data) else { return }
        handle(event)
    }

    private func handle(_ event: PhoneNotificationEvent) {
        let key = "\(event.token):\(event.kind.rawValue):\(event.eventUnixS)"
        guard !recentEventKeys.contains(key) else { return }
        recentEventKeys.append(key)
        if recentEventKeys.count > 64 {
            recentEventKeys.removeFirst(recentEventKeys.count - 64)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onNotification?(event)
        }
    }
}

/// 把圆屏手势转发给 SpringBoard。直连端口失效时写入 App 自己的
/// Documents，由插件以 10ms 周期读取，避免跨 bootstrap namespace 限制。
/// 圆屏触摸手势转发：写进本 App 容器里的 spool 文件，由 SpringBoard 侧的
/// 插件定时取走并注入。高德进程受沙盒限制无法派发 HID 事件，只有 SpringBoard
/// 能真正把触摸打回系统。
final class RemoteTouchGestureForwarder {
    static let spoolFileName = "MotoTouchGesture.spool"
    /// 与通知 spool 相同的共享目录：App 和 SpringBoard 都能读写，
    /// 通知转发就是走这条路验证过的，手势接力复用同一机制。
    static let sharedSpoolPath = "/var/mobile/Documents/MotoTouchGesture.spool"

    func send(kind: UInt8, phase: UInt8, x: UInt16, y: UInt16, scale: UInt8) {
        var payload = Data(capacity: 8)
        payload.append(kind)
        payload.append(phase)
        payload.append(contentsOf: [UInt8(x & 0xff), UInt8((x >> 8) & 0xff)])
        payload.append(contentsOf: [UInt8(y & 0xff), UInt8((y >> 8) & 0xff)])
        payload.append(scale)
        payload.append(0)

        var header = Data(capacity: 4)
        var length = UInt32(payload.count).littleEndian
        header = withUnsafeBytes(of: &length) { Data($0) }
        let frame = header + payload

        guard let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first else { return }
        let url = documents.appendingPathComponent(Self.spoolFileName)
        append(url, frame: frame)
        append(URL(fileURLWithPath: Self.sharedSpoolPath), frame: frame)
    }

    private func append(_ url: URL, frame: Data) {
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            guard manager.createFile(atPath: url.path, contents: nil) else { return }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            if size > 256 * 1024 { try handle.truncate(atOffset: 0) }
            try handle.write(contentsOf: frame)
        } catch {
            // 写失败不影响下一帧，SpringBoard 下次轮询会重新取。
        }
    }
}

// MARK: - 高德导航投屏

/// 高德在前台时，MotoGPS 必须继续运行才能读取插件数据并经蓝牙转发。
/// bluetooth-central 只允许 App 处理蓝牙事件，不能保证定时器和本地 TCP
/// 持续执行；投屏期间用定位后台模式保持链路存活，关闭投屏即停止。
@MainActor
final class MirrorBackgroundLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var wantsUpdates = false

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
    }

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }

    func start() {
        wantsUpdates = true
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestAlwaysAuthorization()
        case .authorizedAlways:
            manager.startUpdatingLocation()
        case .authorizedWhenInUse:
            manager.requestAlwaysAuthorization()
            manager.startUpdatingLocation()
        case .restricted, .denied:
            break
        @unknown default:
            break
        }
    }

    func stop() {
        wantsUpdates = false
        manager.stopUpdatingLocation()
    }

    func requestAlwaysAuthorization() {
        manager.requestAlwaysAuthorization()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wantsUpdates else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingLocation()
        default:
            break
        }
    }
}

/// 插件写入共享偏好域的一条高德导航状态。App 只读，从不写回。
struct NaviMirrorEvent {
    let seq: UInt32
    let eventUnixS: UInt32
    let distanceM: UInt32
    let remainM: UInt32
    let remainS: UInt32
    let speedKPH: UInt32
    let headingDeg: UInt32
    let limitKPH: UInt32
    let exit: UInt32
    let active: Bool
    let source: String
    let maneuver: String
    let instruction: String
    let road: String
    let nextRoad: String
}

/// 读取越狱插件共享的高德导航状态，转成 NaviMirrorEvent。
///
/// 插件把字典写进 CFPreferences 域 `org.example.motogps.navbridge` 的 `nav`
/// 键，写完再 notify_post。TrollStore 下 App 非沙盒，直接读偏好文件最省事；
/// cfprefsd 偶尔还没把新值落盘，文件里读不到 `nav` 时退回 CFPreferences 查询。
final class NaviMirrorBridge {
    static let preferencesDomain = "org.example.motogps.navbridge"
    static let darwinEvent = "org.example.motogps.nav.update"
    static let preferencesPath =
        "/var/mobile/Library/Preferences/org.example.motogps.navbridge.plist"

    var onEvent: ((NaviMirrorEvent) -> Void)?

    private var timer: Timer?
    private var started = false
    /// (seq, ts, active, maneuver, instruction, distance) 签名。Darwin 通知和
    /// 轮询会反复读到同一条记录，签名不变就不回调，省掉重复的 BLE 帧。
    private var lastSignature: String?

    func start() {
        guard !started else { return }
        started = true
        // MotoDarwinNotificationBridge 是单例、只存一个名字，已经被
        // PhoneNotificationBridge 占用；这里自己注册，免得两边互相顶掉。
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<NaviMirrorBridge>
                    .fromOpaque(observer)
                    .takeUnretainedValue()
                    .requestPoll()
            },
            Self.darwinEvent as CFString,
            nil,
            .deliverImmediately
        )
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.requestPoll()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        started = false
        // 观察者指针就是 self，按指针注销比复用 CFNotificationName 桥接更稳。
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    deinit {
        stop()
    }

    /// Darwin 回调的线程不确定，解析和回调都收敛到主线程，lastSignature
    /// 也就不会被并发读写。
    private func requestPoll() {
        if Thread.isMainThread {
            poll()
        } else {
            DispatchQueue.main.async { [weak self] in self?.poll() }
        }
    }

    private func poll() {
        guard let dictionary = readSettings() else { return }
        let event = Self.parse(dictionary)
        let signature = "\(event.seq)|\(event.eventUnixS)|\(event.active)"
            + "|\(event.maneuver)|\(event.instruction)|\(event.distanceM)"
        guard signature != lastSignature else { return }
        lastSignature = signature
        onEvent?(event)
    }

    /// 先读文件（插件写的 bplist），读不到 nav 再走 CFPreferences。
    private func readSettings() -> [String: Any]? {
        if let data = FileManager.default.contents(atPath: Self.preferencesPath),
           let plist = try? PropertyListSerialization.propertyList(
               from: data, options: [], format: nil
           ),
           let root = plist as? [String: Any],
           let nav = root["nav"] as? [String: Any] {
            return nav
        }
        return readPreferencesDomain()
    }

    private func readPreferencesDomain() -> [String: Any]? {
        guard let value = CFPreferencesCopyValue(
            "nav" as CFString,
            Self.preferencesDomain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        ) else { return nil }
        return (value as? NSDictionary) as? [String: Any]
    }

    /// 缺失的键给默认值：插件版本差异不能把整条事件丢掉。
    /// 暴露给 AppModel：TCP 通道（MNAV）收到的字典也复用同一解析逻辑。
    static func parse(_ dictionary: [String: Any]) -> NaviMirrorEvent {
        func number(_ key: String) -> UInt32 {
            (dictionary[key] as? NSNumber)?.uint32Value ?? 0
        }
        return NaviMirrorEvent(
            seq: number("seq"),
            eventUnixS: number("ts"),
            distanceM: number("distance_m"),
            remainM: number("remain_m"),
            remainS: number("remain_s"),
            speedKPH: number("speed_kph"),
            headingDeg: number("heading_deg"),
            limitKPH: number("limit_kph"),
            exit: number("exit"),
            active: (dictionary["active"] as? NSNumber)?.boolValue ?? false,
            source: dictionary["source"] as? String ?? "",
            maneuver: dictionary["maneuver"] as? String ?? "unknown",
            instruction: dictionary["instruction"] as? String ?? "",
            road: dictionary["road"] as? String ?? "",
            nextRoad: dictionary["next_road"] as? String ?? ""
        )
    }
}

// MARK: - 高德导航投屏接收

/// 接收越狱插件经回环 TCP 送来的导航投屏 JPEG。
///
/// 帧格式：16 字节头 "MFR1" + frameID(u32 BE) + width(u16 BE)
/// + height(u16 BE) + jpegLen(u32 BE)，后接 JPEG 数据。
/// 走 TCP 而不是 HTTP，是为了绕开 ATS 对本地明文请求的限制。
final class NavFrameReceiver {
    static let port: UInt16 = 47_823

    var onFrame: ((Data, UInt16, UInt16) -> Void)?
    /// 插件采集与回环发送采样（MSTS UTF-8 文本帧）。
    var onSample: ((String) -> Void)?
    /// 收到插件的结构化导航数据（MNAV 帧）。
    var onNavEvent: (([String: Any]) -> Void)?
    /// 收到插件的注入心跳（MHEL 帧），可确认插件已加载进高德进程。
    var onPluginHello: (([String: Any]) -> Void)?
    /// 本地回环监听状态（true = 已经在 127.0.0.1:47823 上监听）。排障用。
    var onListenerState: ((Bool) -> Void)?
    private(set) var isListening = false
    private(set) var acceptedConnections = 0
    /// 当前控制状态（MCTL 帧），新连接建立时立即下发。
    private var pendingControl: Data?

    private let queue = DispatchQueue(label: "motogps.navframe.receiver")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var retryWork: DispatchWorkItem?
    /// TCP 接收可能一次解出多张 JPEG。主线程繁忙时不能逐张排回调，否则
    /// 即使后面的发送泵只保留最新帧，主线程队列里仍已积了一批旧画面。
    private let frameDeliveryLock = NSLock()
    private var pendingFrame: (jpeg: Data, width: UInt16, height: UInt16)?
    private var frameDeliveryScheduled = false

    func start() {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: Self.port)!
        )
        do {
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.isListening = true
                    Diag.log("navframe listener ready on 127.0.0.1:\(Self.port)")
                    DispatchQueue.main.async { self?.onListenerState?(true) }
                case let .failed(error):
                    NSLog("navframe listener failed: %@", "\(error)")
                    Diag.log("navframe listener failed: \(error)")
                    self?.isListening = false
                    self?.listener = nil
                    DispatchQueue.main.async { self?.onListenerState?(false) }
                    self?.scheduleRestart()
                case .cancelled:
                    self?.isListening = false
                    DispatchQueue.main.async { self?.onListenerState?(false) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("navframe listener start failed: %@", "\(error)")
            Diag.log("navframe listener start failed: \(error)")
            DispatchQueue.main.async { [weak self] in self?.onListenerState?(false) }
            scheduleRestart()
        }
    }

    /// 端口被占用/系统临时拒绝时每 2 秒重试一次，不能只试一次就永久放弃——
    /// 高德插件每 0.5 秒连一次，App 这边一次绑定失败就会一直显示「插件未连接」。
    private func scheduleRestart() {
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.start() }
        retryWork = work
        queue.asyncAfter(deadline: .now() + 2, execute: work)
    }

    func stop() {
        retryWork?.cancel()
        retryWork = nil
        listener?.cancel()
        listener = nil
        isListening = false
        for connection in connections.values {
            connection.cancel()
        }
        connections.removeAll()
    }

    /// 把总开关广播给所有已连接的插件。协议保留 mode=live 兼容旧插件，
    /// App 不再向用户提供模式选择。
    func broadcastControl(enabled: Bool, wifiHighQuality: Bool = false,
                          openControlCenter: Bool = false) {
        let payload: [String: Any] = [
            "enabled": enabled,
            "mode": "live",
            "wifiQuality": wifiHighQuality,
            // 不再额外下移取图窗口，避免当前位置被压到圆屏底缘。
            "verticalOffset": 0,
            // 切到 Wi-Fi 时让 SpringBoard 插件把控制中心拉下来，
            // 用户直接点「个人热点」电源键即可（App 自己做不到）。
            "openControlCenter": openControlCenter,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var frame = Data([0x4D, 0x43, 0x54, 0x4C]) // "MCTL"
        let length = UInt32(data.count).bigEndian
        withUnsafeBytes(of: length) { frame.append(contentsOf: $0) }
        frame.append(data)
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingControl = frame
            for connection in self.connections.values {
                connection.send(content: frame, completion: .contentProcessed { _ in })
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        acceptedConnections += 1
        Diag.log("navframe accepted connection #\(acceptedConnections)")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Diag.log("navframe connection closed")
                self?.connections.removeValue(forKey: key)
            default:
                break
            }
        }
        connection.start(queue: queue)
        if let control = pendingControl {
            connection.send(content: control, completion: .contentProcessed { _ in })
        }
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                NSLog("navframe connection error: %@", "\(error)")
                connection.cancel()
                return
            }
            var pending = buffer
            if let data {
                pending.append(data)
            }
            pending = self.drain(pending)
            // 长时间失步时防止残余字节无限增长（也会拖慢 drain）。
            if pending.count > 4 * 1024 * 1024 {
                pending = Data()
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: pending)
        }
    }

    private func deliverLatestFrame(_ jpeg: Data, width: UInt16, height: UInt16) {
        frameDeliveryLock.lock()
        pendingFrame = (jpeg, width, height)
        if frameDeliveryScheduled {
            frameDeliveryLock.unlock()
            return
        }
        frameDeliveryScheduled = true
        frameDeliveryLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frameDeliveryLock.lock()
            let frame = self.pendingFrame
            self.pendingFrame = nil
            self.frameDeliveryScheduled = false
            let callback = self.onFrame
            self.frameDeliveryLock.unlock()
            guard let frame else { return }
            callback?(frame.jpeg, frame.width, frame.height)
        }
    }

    /// 解析缓冲区里的完整帧，返回剩余未凑齐的字节。
    /// 支持 MFR1（实时画面，16 字节头）、MNAV（结构化导航 JSON）、
    /// MHEL（注入心跳 JSON）、MSTS（采集采样 UTF-8 文本）。头部失步时逐字节丢弃重找 magic。
    private func drain(_ input: Data) -> Data {
        // 用数组 + 游标取代 Data.removeFirst：后者在大缓冲区上既慢，又会触发
        // Swift 运行时边界检查陷阱（SIGTRAP，drain 内崩溃导致 App 被重启）。
        let bytes = [UInt8](input)
        var cursor = 0
        let total = bytes.count
        while total - cursor >= 4 {
            let b0 = bytes[cursor]
            let b1 = bytes[cursor + 1]
            let b2 = bytes[cursor + 2]
            let b3 = bytes[cursor + 3]
            let isFrame = b0 == 0x4D && b1 == 0x46 && b2 == 0x52 && b3 == 0x31 // MFR1
            let isNav = b0 == 0x4D && b1 == 0x4E && b2 == 0x41 && b3 == 0x56 // MNAV
            let isHello = b0 == 0x4D && b1 == 0x48 && b2 == 0x45 && b3 == 0x4C // MHEL
            let isSample = b0 == 0x4D && b1 == 0x53 && b2 == 0x54 && b3 == 0x53 // MSTS

            if isFrame {
                guard total - cursor >= 16 else { break }
                let width = UInt16(bytes[cursor + 8]) << 8 | UInt16(bytes[cursor + 9])
                let height = UInt16(bytes[cursor + 10]) << 8 | UInt16(bytes[cursor + 11])
                let length = Int(bytes[cursor + 12]) << 24 | Int(bytes[cursor + 13]) << 16
                    | Int(bytes[cursor + 14]) << 8 | Int(bytes[cursor + 15])
                guard length > 0, length <= 512 * 1_024 else {
                    cursor += 1
                    continue
                }
                guard total - cursor >= 16 + length else { break }
                let jpeg = Data(bytes[(cursor + 16) ..< (cursor + 16 + length)])
                deliverLatestFrame(jpeg, width: width, height: height)
                cursor += 16 + length
            } else if isNav || isHello || isSample {
                guard total - cursor >= 8 else { break }
                let length = Int(bytes[cursor + 4]) << 24 | Int(bytes[cursor + 5]) << 16
                    | Int(bytes[cursor + 6]) << 8 | Int(bytes[cursor + 7])
                guard length > 0, length <= 256 * 1_024 else {
                    cursor += 1
                    continue
                }
                guard total - cursor >= 8 + length else { break }
                let payload = Data(bytes[(cursor + 8) ..< (cursor + 8 + length)])
                cursor += 8 + length
                if isSample {
                    if let text = String(data: payload, encoding: .utf8), let cb = onSample {
                        DispatchQueue.main.async { cb(text) }
                    }
                } else if let dict = (try? JSONSerialization.jsonObject(with: payload))
                    as? [String: Any] {
                    if isHello, let cb = onPluginHello {
                        DispatchQueue.main.async { cb(dict) }
                    } else if !isHello, let cb = onNavEvent {
                        DispatchQueue.main.async { cb(dict) }
                    }
                }
            } else {
                cursor += 1
            }
        }
        if cursor == 0 { return input }
        if cursor >= total { return Data() }
        return Data(bytes[cursor...])
    }
}
