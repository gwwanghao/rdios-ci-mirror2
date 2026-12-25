import CoreBluetooth
import Foundation

/// ELM327 蓝牙 OBD 盒会话。
///
/// 圆屏没有 OBD 口，手机自己连一个 ELM327 兼容的蓝牙盒，按 OBD-II Mode 01
/// 读 PID、按 Mode 03 读故障码、按 PID 41 读就绪状态，读到的结果既在 App 的
/// 「车辆信息」页展示，也用 0x2F 下发给圆屏显示。
///
/// 协议要点（ELM327 AT 命令 + SAE J1979 响应）：
///   • 初始化：ATZ → ATE0 → ATL0 → ATS0 → ATH0 → ATI → ATSP0 → 0100
///   • 读 PID：直接发 "010C" 这类 Mode 01 命令，响应是 "41 0C xx xx"
///   • 读故障码：发 "03"，响应 "43 xx xx …"
///   • 就绪状态：发 "0141"，响应 "41 41 xx xx"
///   • 清故障码：发 "04"
///
/// 命令用队列 + 超时驱动：每发一条就等一行响应（或 1.5 秒超时），再发下一条。
/// 这样各家盒子的回显、"OK"、横幅文字都能被统一消化。
@MainActor
final class OBDSession: NSObject, ObservableObject {
    enum Status: Equatable {
        case idle
        case scanning
        case connecting(String)
        case initializing(String)
        case ready(String)
        case failed(String)

        var isReady: Bool { if case .ready = self { return true }; return false }
        var text: String {
            switch self {
            case .idle: return "未连接"
            case .scanning: return "正在搜索 OBD 设备…"
            case .connecting(let name): return "正在连接 \(name)…"
            case .initializing(let name): return "初始化 \(name)…"
            case .ready(let name): return "已连接 \(name)"
            case .failed(let reason): return reason
            }
        }
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var samples: [String: OBDSample] = [:]
    @Published private(set) var dtcCodes: [OBDCode] = []
    @Published private(set) var readiness = OBDReadiness.empty
    @Published private(set) var protocolName = ""
    @Published private(set) var adapterVersion = ""
    @Published private(set) var availableDevices: [String] = []
    /// 最近一次收到有效 PID 数据的时间。油耗累计按它推进：数据停了就别拿旧值
    /// 继续算，否则停车后油耗会自己往上漂。
    @Published private(set) var lastUpdate: Date?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    /// 通知特征（盒子的回传通道）。单特征透传盒里它和写特征是同一个。
    private var notifyCharacteristic: CBCharacteristic?
    private var rxBuffer = ""
    private var pollTimer: Timer?

    /// 待发命令队列（初始化序列）。
    private var commandQueue: [String] = []
    /// 正在等哪一条命令的响应。
    private var awaiting = false
    private var responseDeadline: Date?
    private var lastCommand = ""
    /// 当前响应要按哪种语义处理。
    private var pendingKind: PendingKind = .initialize
    private var pendingPID = ""
    private var wantsDTC = false
    private var wantsReadiness = false
    private var bestRSSI = -1000
    /// 0100 返回的 PID 支持位图（bit n 表示 PID n 支持）。
    private var supportedMask: UInt32 = 0
    private var hasSupportedMask = false
    private enum PendingKind { case initialize, pid, dtc, readiness, clearDTC }

    private static let initSequence = [
        "ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATI", "ATSP0", "0100",
    ]

    // MARK: - 对外操作

    /// 开始搜索并连接 OBD 盒。
    func connect() {
        disconnect()
        status = .scanning
        availableDevices = []
        let manager = CBCentralManager(delegate: self, queue: .main,
                                      options: [CBCentralManagerOptionShowPowerAlertKey: false])
        central = manager
        if manager.state == .poweredOn {
            manager.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    /// 断开并回到未连接状态。
    func disconnect() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let peripheral, let central {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        writeCharacteristic = nil
        rxBuffer = ""
        commandQueue = []
        awaiting = false
        pendingKind = .initialize
        if status != .idle { status = .idle }
    }

    /// 读取故障码。
    func readDTC() {
        guard status.isReady else { return }
        wantsDTC = true
    }

    /// 清除故障码（Mode 04）。
    func clearDTC() {
        guard status.isReady else { return }
        enqueue(["04"], kind: .clearDTC)
    }

    /// 读取就绪状态（PID 41）。
    func readReadiness() {
        guard status.isReady else { return }
        wantsReadiness = true
    }

    /// 当前是否已连上并能读到数据。
    var hasLiveData: Bool { status.isReady && !samples.isEmpty }

    // MARK: - 命令调度

    private func enqueue(_ commands: [String], kind: PendingKind) {
        commandQueue.append(contentsOf: commands)
        pendingKind = kind
        if !awaiting { sendNext() }
    }

    private func sendNext() {
        guard !commandQueue.isEmpty else {
            awaiting = false
            responseDeadline = nil
            return
        }
        let command = commandQueue.removeFirst()
        lastCommand = command
        awaiting = true
        responseDeadline = Date().addingTimeInterval(1.5)
        send(command)
    }

    private func send(_ command: String) {
        guard let peripheral, let characteristic = writeCharacteristic else { return }
        peripheral.writeValue(Data((command + "\r").utf8),
                              for: characteristic, type: .withResponse)
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    private func tick() {
        checkTimeout()
        guard status.isReady, !awaiting, commandQueue.isEmpty else { return }
        if wantsDTC {
            wantsDTC = false
            enqueue(["03"], kind: .dtc)
            return
        }
        if wantsReadiness {
            wantsReadiness = false
            enqueue(["0141"], kind: .readiness)
            return
        }
        let list = OBDPIDCatalog.polled
        guard !list.isEmpty else { return }
        let pid = list[pollIndex % list.count]
        pollIndex += 1
        pendingPID = pid.id
        enqueue([pid.id], kind: .pid)
    }

    private var pollIndex = 0

    // MARK: - 响应解析

    private func handle(text raw: String) {
        let normalized = raw.replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
        guard !normalized.isEmpty else { return }
        // 去掉命令回显。
        if normalized == lastCommand { return }
        if normalized.contains("NO DATA") {
            finishPending(supported: false)
            return
        }
        if normalized.contains("UNABLE TO CONNECT") || normalized.contains("BUS INIT") {
            fail("OBD 盒通信失败：\(normalized)")
            return
        }
        if normalized.hasPrefix("AT") {
            handleATResponse(normalized)
            return
        }
        let bytes = normalized.compactMap { UInt8(String($0), radix: 16) }
        guard bytes.count >= 2 else { return }
        switch pendingKind {
        case .pid: handlePID(bytes)
        case .dtc: handleDTC(bytes)
        case .readiness: handleReadiness(bytes)
        case .clearDTC:
            // 清码后立刻重读一次故障码，页面自己就刷新了。
            pendingCommandDone()
            wantsDTC = true
        case .initialize:
            pendingCommandDone()
        }
    }

    private func pendingCommandDone() {
        awaiting = false
        responseDeadline = nil
        sendNext()
    }

    private func handleATResponse(_ text: String) {
        if text.contains("ELM327") {
            adapterVersion = text
            protocolName = "ELM327"
            pendingCommandDone()
            return
        }
        if lastCommand == "ATI" {
            adapterVersion = text
            pendingCommandDone()
            return
        }
        if lastCommand == "ATSP0" {
            protocolName = "自动协议"
            pendingCommandDone()
            return
        }
        if text.contains("OK") {
            pendingCommandDone()
            return
        }
        pendingCommandDone()
    }

    private func handlePID(_ bytes: [UInt8]) {
        guard bytes[0] == 0x41 else {
            finishPending(supported: false)
            return
        }
        let pid = String(format: "%02X", bytes[1])
        let data = Array(bytes.dropFirst(2))
        if pid == "00" {
            // 支持位图：41 00 + 4 字节掩码（每个字节覆盖 8 个 PID）。
            var mask: UInt32 = 0
            for (index, byte) in data.prefix(4).enumerated() {
                mask |= UInt32(byte) << UInt32((3 - index) * 8)
            }
            supportedMask = mask
            hasSupportedMask = true
            finishPending(supported: true)
            status = .ready(peripheral?.name ?? "OBD")
            startPolling()
            return
        }
        guard let info = OBDPIDCatalog.info(for: pid) else {
            finishPending(supported: false)
            return
        }
        guard let value = Self.decode(pid: pid, data: data) else {
            samples[pid] = OBDSample(pid: pid, value: .nan, unit: info.unit,
                                     name: info.name, group: info.group,
                                     digits: info.digits, supported: false)
            finishPending(supported: false)
            return
        }
        samples[pid] = OBDSample(pid: pid, value: value, unit: info.unit,
                                 name: info.name, group: info.group,
                                 digits: info.digits, supported: true)
        lastUpdate = Date()
        finishPending(supported: true)
    }

    private func handleDTC(_ bytes: [UInt8]) {
        guard bytes[0] == 0x43 else {
            finishPending(supported: false)
            return
        }
        var codes: [OBDCode] = []
        var index = 1
        while index + 1 < bytes.count {
            let first = bytes[index]
            let second = bytes[index + 1]
            if first == 0x00 && second == 0x00 { break }
            let prefix: Character
            switch first >> 6 {
            case 0: prefix = "P"
            case 1: prefix = "C"
            case 2: prefix = "B"
            default: prefix = "U"
            }
            let code = String(prefix) + String(format: "%02X%02X", first & 0x3F, second)
            codes.append(OBDCode.describe(code))
            index += 2
        }
        dtcCodes = codes
        finishPending(supported: true)
    }

    private func handleReadiness(_ bytes: [UInt8]) {
        guard bytes[0] == 0x41, bytes[1] == 0x41 else {
            finishPending(supported: false)
            return
        }
        let mask = bytes.count >= 3 ? bytes[2] : 0
        var monitors: [OBDReadinessMonitor] = []
        for (index, name) in OBDReadiness.monitorNames.enumerated() {
            let bit = UInt8(1) << UInt8(index)
            monitors.append(OBDReadinessMonitor(name: name, complete: (mask & bit) != 0))
        }
        readiness = OBDReadiness(milOn: dtcCodes.contains { $0.code.hasPrefix("P") },
                                 monitors: monitors)
        finishPending(supported: true)
    }

    private func finishPending(supported: Bool) {
        if !supported, !pendingPID.isEmpty,
           let info = OBDPIDCatalog.info(for: pendingPID) {
            samples[pendingPID] = OBDSample(pid: pendingPID, value: .nan, unit: info.unit,
                                            name: info.name, group: info.group,
                                            digits: info.digits, supported: false)
        }
        pendingCommandDone()
    }

    private func fail(_ reason: String) {
        status = .failed(reason)
    }

    /// 命令超时：记一笔，然后继续发下一条，别让一条不回的命令卡死整条队列。
    func checkTimeout() {
        guard awaiting, let deadline = responseDeadline else { return }
        guard Date() >= deadline else { return }
        awaiting = false
        responseDeadline = nil
        if pendingKind == .pid {
            finishPending(supported: false)
        } else {
            sendNext()
        }
    }

    // MARK: - PID 解码

    /// OBD-II Mode 01 常用 PID 的解码公式（SAE J1979）。
    ///
    /// A = 第 1 个字节，B = 第 2 个字节（多字节项先按 A×256+B 合成）。
    /// 公式全部照 SAE J1979 标准抄，不做经验修正。
    static func decode(pid: String, data: [UInt8]) -> Double? {
        func byte(_ index: Int) -> UInt8 {
            index < data.count ? data[index] : 0
        }
        /// 合成 16 位无符号值。
        func word() -> Double {
            Double(byte(0)) * 256.0 + Double(byte(1))
        }
        switch pid {
        // ── 转速 / 车速 ──
        case "010C":                       // 转速 = (A*256 + B) / 4
            return word() / 4.0
        case "010D":                       // 车速 = A
            return Double(byte(0))
        // ── 温度：A - 40 ──
        case "0105", "010F", "0146", "015C", "013C", "013D", "013E", "013F":
            return Double(Int(byte(0)) - 40)
        // ── 百分比：A * 100 / 255 ──
        case "0104",                        // 发动机负荷
             "0111",                        // 节气门位置
             "012F",                        // 油量液位
             "012E",                        // 蒸发净化命令
             "0143",                        // 绝对载荷
             "0145",                        // 相对节气门位置
             "0147", "0148",                // 节气门位置绝对值 B / C
             "0149", "014A",                // 加速踏板位置 D / E
             "0152":                        // 乙醇百分比
            return Double(byte(0)) * 100.0 / 255.0
        // ── 压力 ──
        case "010B", "0133":                // 进气歧管压力 / 大气压力 = A kPa
            return Double(byte(0))
        case "010A", "0122":                // 燃油压力（表压 / 相对真空）= A*3 kPa
            return Double(byte(0)) * 3.0
        case "0123", "0159":                // 燃油压力（直喷 / 绝对）= (A*256+B)*10 kPa
            return word() * 10.0
        case "0153", "0154":                // 蒸汽 / 蒸发系统压力：0.5 Pa/bit
            return word() * 0.5 / 1000.0
        // ── 电气 ──
        case "0142":                        // 控制模块电压 = (A*256 + B) / 1000
            return word() / 1000.0
        // ── 空气流量 ──
        case "0110", "0150":                // 空气流量 = (A*256 + B) / 100 g/s
            return word() / 100.0
        // ── 燃油修正：(A - 128) * 100 / 128 ──
        case "0106", "0107", "0108", "0109", "0155", "0156", "0157", "0158":
            return (Double(Int(byte(0)) - 128)) * 100.0 / 128.0
        // ── 位编码（取原始字节即可） ──
        case "0103", "0112", "012C", "012D", "0151":
            return Double(byte(0))
        // ── 点火提前角 = A/2 - 64 ──
        case "010E":
            return Double(byte(0)) / 2.0 - 64.0
        // ── 喷油正时 = ((A*256 + B) - 26880) / 128 ──
        case "015D":
            return (word() - 26880.0) / 128.0
        // ── 发动机燃油速率 = (A*256 + B) * 0.05 L/h（ECU 直读，最准） ──
        case "015E":
            return word() * 0.05
        // ── 秒数：2 字节 ──
        case "011F", "0130", "014D", "014E":
            return word()
        // ── 故障灯亮后行驶里程 = A km ──
        case "0121":
            return Double(byte(0))
        // ── 总里程：4 字节 A*2^24 + B*2^16 + C*2^8 + D ──
        case "0131":
            return Double(byte(0)) * 16777216.0 + Double(byte(1)) * 65536.0
                 + Double(byte(2)) * 256.0 + Double(byte(3))
        default:
            return nil
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension OBDSession: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            if state == .poweredOn {
                central.scanForPeripherals(
                    withServices: nil,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            } else if state == .poweredOff {
                self.fail("蓝牙已关闭")
            } else if state == .unauthorized {
                self.fail("没有蓝牙权限")
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertised = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let name = peripheral.name ?? ""
        let upper = name.uppercased()
        let looksLikeOBD = advertised.contains { $0.uuidString.uppercased() == "F0F0" }
            || upper.contains("OBD") || upper.contains("ELM")
            || upper.contains("V-LINK") || upper.contains("VGATE")
            || upper.contains("ICAR") || upper.contains("CAR") && upper.contains("OBD")
        guard looksLikeOBD else { return }
        Task { @MainActor in
            let label = name.isEmpty ? "OBD 设备" : name
            if !self.availableDevices.contains(label) {
                self.availableDevices.append(label)
            }
            guard self.peripheral == nil else {
                // 已经连上一台；只有发现信号明显更好的才换。
                if RSSI.intValue > self.bestRSSI + 15 {
                    self.bestRSSI = RSSI.intValue
                    central.cancelPeripheralConnection(self.peripheral!)
                    self.peripheral = nil
                    self.status = .connecting(label)
                    central.connect(peripheral, options: nil)
                    self.peripheral = peripheral
                }
                return
            }
            self.bestRSSI = RSSI.intValue
            self.status = .connecting(label)
            central.connect(peripheral, options: nil)
            self.peripheral = peripheral
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didConnect peripheral: CBPeripheral
    ) {
        Task { @MainActor in
            self.status = .initializing(peripheral.name ?? "OBD")
            peripheral.delegate = self
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.fail("连接 OBD 失败：\(error?.localizedDescription ?? "未知错误")")
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.awaiting = false
            self.commandQueue = []
            if self.status.isReady {
                self.status = .failed("OBD 已断开")
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension OBDSession: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil, let characteristics = service.characteristics else { return }
        Task { @MainActor in
            for characteristic in characteristics {
                let uuid = characteristic.uuid.uuidString.uppercased()
                // 常见的 ELM327 BLE 通道对：写 FEF4 / 通知 FEF5，老盒子用
                // FEE1/FEE9 或 FEA1/FEA9，还有单特征 F0F0 透传。
                if Self.writeUUIDs.contains(uuid) {
                    self.writeCharacteristic = characteristic
                }
                if Self.notifyUUIDs.contains(uuid) {
                    self.notifyCharacteristic = characteristic
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                if uuid == "F0F0" {
                    self.writeCharacteristic = characteristic
                    self.notifyCharacteristic = characteristic
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
            guard self.writeCharacteristic != nil else {
                self.fail("这个 OBD 盒不是标准 ELM327 蓝牙通道")
                return
            }
            // 先跑一遍初始化序列，逐条等回应。
            self.commandQueue = Self.initSequence
            self.pendingKind = .initialize
            self.awaiting = false
            self.sendNext()
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let value = characteristic.value else { return }
        let text = String(data: value, encoding: .utf8) ?? ""
        Task { @MainActor in
            self.rxBuffer += text
            while let index = self.rxBuffer.firstIndex(of: "\n") {
                let line = String(self.rxBuffer[self.rxBuffer.startIndex..<index])
                self.rxBuffer.removeSubrange(self.rxBuffer.startIndex...index)
                self.handle(text: line)
            }
            self.checkTimeout()
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        // 写失败没有可恢复的动作，交给下一次轮询重试。
    }

    private static let writeUUIDs: Set<String> = ["FEF4", "FEE1", "FEA1", "18F0", "F0F0"]
    private static let notifyUUIDs: Set<String> = ["FEF5", "FEE9", "FEA9", "2AF0", "F0F0"]
}
