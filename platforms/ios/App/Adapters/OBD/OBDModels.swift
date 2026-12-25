import Foundation

/// OBD-II 功能分组。沿用 YMOBD 的功能划分，页面上按组折叠展示。
enum OBDFunction: String, CaseIterable, Identifiable {
    case engine = "发动机"
    case fuel = "燃油系统"
    case intake = "进气系统"
    case emissions = "排放系统"
    case cooling = "冷却系统"
    case electric = "电气系统"
    case drive = "行驶数据"
    case readiness = "就绪状态"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .engine: return "gauge.with.dots.needle.67percent"
        case .fuel: return "fuelpump"
        case .intake: return "wind"
        case .emissions: return "leaf"
        case .cooling: return "thermometer.medium"
        case .electric: return "bolt"
        case .drive: return "road.lanes"
        case .readiness: return "checkmark.seal"
        }
    }
}

/// 一个 OBD-II 标准 PID：编号、中文名、单位、所属功能组。
struct OBDPID: Hashable, Identifiable {
    let id: String
    let name: String
    let unit: String
    let group: OBDFunction
    /// 十进制有效位（用于格式化显示）。
    let digits: Int

    init(_ id: String, _ name: String, _ unit: String,
         _ group: OBDFunction, digits: Int = 0) {
        self.id = id
        self.name = name
        self.unit = unit
        self.group = group
        self.digits = digits
    }
}

/// PID 目录。`all` 是 OBD-II Mode 01 完整标准表（与 YMOBD 一致），
/// `polled` 是 App 实时轮询的那一组。
enum OBDPIDCatalog {
    static let all: [OBDPID] = [
        // ── 发动机 ──
        OBDPID("0104", "发动机负荷", "%", .engine, digits: 1),
        OBDPID("010C", "发动机转速", "r/min", .engine),
        OBDPID("010D", "车辆速度", "km/h", .drive),
        OBDPID("010E", "点火提前角", "°", .engine, digits: 1),
        OBDPID("0111", "节气门位置", "%", .intake, digits: 1),
        OBDPID("0112", "空气状态", "", .intake),
        OBDPID("0143", "绝对载荷", "%", .engine, digits: 1),
        OBDPID("0145", "相对节气门位置", "%", .intake, digits: 1),
        OBDPID("0147", "节气门位置绝对值 B", "%", .intake, digits: 1),
        OBDPID("0148", "节气门位置绝对值 C", "%", .intake, digits: 1),
        OBDPID("0149", "加速踏板位置 D", "%", .engine, digits: 1),
        OBDPID("014A", "加速踏板位置 E", "%", .engine, digits: 1),
        OBDPID("0155", "短期二次氧传感器修正 Bank 1", "%", .emissions, digits: 1),
        OBDPID("0156", "长期二次氧传感器修正 Bank 1", "%", .emissions, digits: 1),
        OBDPID("0157", "短期二次氧传感器修正 Bank 2", "%", .emissions, digits: 1),
        OBDPID("0158", "长期二次氧传感器修正 Bank 2", "%", .emissions, digits: 1),
        OBDPID("015C", "发动机机油温度", "℃", .cooling),
        OBDPID("015D", "喷油正时", "°", .engine, digits: 1),
        OBDPID("015E", "发动机燃油速率", "L/h", .fuel, digits: 2),

        // ── 燃油系统 ──
        OBDPID("0103", "燃油系统状态", "", .fuel),
        OBDPID("0106", "短期燃油修正 Bank 1", "%", .fuel, digits: 1),
        OBDPID("0107", "长期燃油修正 Bank 1", "%", .fuel, digits: 1),
        OBDPID("0108", "短期燃油修正 Bank 2", "%", .fuel, digits: 1),
        OBDPID("0109", "长期燃油修正 Bank 2", "%", .fuel, digits: 1),
        OBDPID("010A", "燃油压力（表压）", "kPa", .fuel),
        OBDPID("0122", "燃油压力（相对歧管真空）", "kPa", .fuel),
        OBDPID("0123", "燃油压力（直喷）", "kPa", .fuel),
        OBDPID("012F", "油量液位情况", "%", .fuel, digits: 1),
        OBDPID("0151", "燃油类型", "", .fuel),
        OBDPID("0152", "乙醇百分比", "%", .fuel, digits: 1),
        OBDPID("0159", "燃油压力（绝对）", "kPa", .fuel),
        // ── 进气系统 ──
        OBDPID("010B", "进气歧管压力", "kPa", .intake),
        OBDPID("010F", "进气温度", "℃", .intake),
        OBDPID("0110", "空气流量速率", "g/s", .intake, digits: 2),
        OBDPID("0146", "环境空气温度", "℃", .cooling),
        OBDPID("0150", "空气流量传感器最大值", "g/s", .intake, digits: 2),
        OBDPID("0153", "蒸汽系统压力绝对值", "kPa", .emissions, digits: 2),
        OBDPID("0154", "蒸发系统压力", "kPa", .emissions, digits: 2),

        // ── 排放系统 ──
        OBDPID("012C", "废气循环", "", .emissions),
        OBDPID("012D", "废气循环错误", "", .emissions),
        OBDPID("012E", "蒸发净化命令", "%", .emissions, digits: 1),
        OBDPID("013C", "催化剂温度 Bank 1", "℃", .emissions),
        OBDPID("013D", "催化剂温度 Bank 2", "℃", .emissions),
        OBDPID("013E", "催化剂温度 Bank 1-2", "℃", .emissions),
        OBDPID("013F", "催化剂温度 Bank 2-2", "℃", .emissions),

        // ── 冷却系统 ──
        OBDPID("0105", "冷却液温度", "℃", .cooling),

        // ── 电气系统 ──
        OBDPID("0142", "控制模块电压", "V", .electric, digits: 2),

        // ── 行驶数据 ──
        OBDPID("0121", "故障灯亮后行驶里程", "km", .drive),
        OBDPID("0131", "总里程", "km", .drive),
        OBDPID("011F", "发动机启动后运行时间", "s", .drive),
        OBDPID("014D", "故障灯亮后运行时间", "s", .drive),
        OBDPID("014E", "清码后运行时间", "s", .drive),
        OBDPID("0130", "清码后热车时间", "s", .drive),
        OBDPID("0133", "大气压力", "kPa", .drive),
    ]

    /// 实时轮询的 PID。顺序即请求顺序：越关键的越靠前，断连时优先保住。
    static let polled: [OBDPID] = [
        OBDPID("010C", "发动机转速", "r/min", .engine),
        OBDPID("010D", "车辆速度", "km/h", .drive),
        OBDPID("0105", "冷却液温度", "℃", .cooling),
        OBDPID("010F", "进气温度", "℃", .intake),
        OBDPID("0111", "节气门位置", "%", .intake, digits: 1),
        OBDPID("0104", "发动机负荷", "%", .engine, digits: 1),
        OBDPID("010B", "进气歧管压力", "kPa", .intake),
        OBDPID("0142", "控制模块电压", "V", .electric, digits: 2),
        OBDPID("012F", "油量液位情况", "%", .fuel, digits: 1),
        OBDPID("0110", "空气流量速率", "g/s", .intake, digits: 2),
        OBDPID("015E", "发动机燃油速率", "L/h", .fuel, digits: 2),
        OBDPID("0131", "总里程", "km", .drive),
        OBDPID("0146", "环境空气温度", "℃", .cooling),
        OBDPID("015C", "发动机机油温度", "℃", .cooling),
    ]

    static func info(for pid: String) -> OBDPID? {
        all.first { $0.id == pid }
    }
}

/// 一次 PID 采样结果。
struct OBDSample: Equatable {
    let pid: String
    let value: Double
    let unit: String
    let name: String
    let group: OBDFunction
    let digits: Int
    /// 该 PID 是否被 ECU 支持（不支持时值为 nil）。
    let supported: Bool

    var text: String {
        guard supported else { return "--" }
        if digits > 0 {
            return String(format: "%.\(digits)f", value)
        }
        return String(format: "%.0f", value)
    }

    static func missing(_ pid: String) -> OBDSample? {
        guard let info = OBDPIDCatalog.info(for: pid) else { return nil }
        return OBDSample(pid: pid, value: .nan, unit: info.unit, name: info.name,
                         group: info.group, digits: info.digits, supported: false)
    }
}

/// 12-25（需求 5）：圆屏「车辆信息」详情页可显示的字段。
/// 位序与固件 vehicle_page.h 的 VEHICLE_FIELD_* 严格一致。
///
/// 用 struct 而不是 enum：位掩码的 raw value（1<<7 这种移位表达式）
/// 在 Swift 的 enum raw value 里必须是字面量，移位表达式不合法。
enum VehicleField: UInt16, CaseIterable, Identifiable {
    case rpm = 0b0000_0001   // 转速
    case speed = 0b0000_0010  // 车速
    case coolant = 0b0000_0100  // 水温
    case battery = 0b0000_1000  // 电压
    case fuel = 0b0001_0000  // 油量
    case dtc = 0b0010_0000  // 故障码
    case odometer = 0b0100_0000  // 总里程
    case intake = 0b1000_0000  // 进气温度

    var id: UInt16 { rawValue }

    var title: String {
        switch self {
        case .rpm: return "转速"
        case .speed: return "车速"
        case .coolant: return "水温"
        case .battery: return "电压"
        case .fuel: return "油量"
        case .dtc: return "故障码"
        case .odometer: return "总里程"
        case .intake: return "进气温度"
        }
    }

    var unit: String {
        switch self {
        case .rpm: return "r/min"
        case .speed: return "km/h"
        case .coolant, .intake: return "℃"
        case .battery: return "V"
        case .fuel: return "%"
        case .dtc: return "个"
        case .odometer: return "km"
        }
    }

    /// 默认全开。
    static let all: UInt16 = VehicleField.allCases.reduce(0) { $0 | $1.rawValue }
}

/// 下发给圆屏的车辆信息快照（协议 0x2F）。
///
/// 缩放倍率各不相同，必须与固件 vehicle_page.cpp 的显示口径一致：
///   · rpm / speedKph / coolantC / intakeC / mapKpa / ambientC / odometerKm
///     —— 原值；
///   · throttlePct / loadPct / fuelPct —— ×10（0.1%）；
///   · fuelRateLph —— ×10（0.1 L/h）；
///   · batteryV —— ×1000（mV）。
/// 缺失用 noValue 哨兵，圆屏据此留空而不是显示 0。
struct RoundObdSnapshot {
    var connected = false
    var rpm: Int?
    var speedKph: Int?
    var coolantC: Int?
    var intakeC: Int?
    var throttlePct: Double?
    var loadPct: Double?
    var mapKpa: Int?
    var batteryV: Double?
    var fuelPct: Double?
    var fuelRateLph: Double?
    var ambientC: Int?
    var odometerKm: Int?
    var dtcCount = 0
    var mil = false
    /// ISO 15031-6 燃油类型编码：0 汽油 / 1 柴油 / 2 乙醇 / 3 混动 / 4 电动。
    var fuelType: UInt8 = 0
    var tripKm = 0
    /// 12-25（需求 5）：圆屏「车辆信息」详情页要显示哪些字段（位掩码）。
    /// 语义与固件 vehicle_page.h 的 VEHICLE_FIELD_* 一致。
    var fieldMask: UInt16 = VehicleField.all

    /// 协议哨兵：手机侧没有这个 PID。
    static let noValue: Int16 = 0x7FFF
    /// 总里程用 u32 传，哨兵单独一个 32 位值。
    static let noValueU32: UInt32 = 0xFFFF_FFFF

    private func scaled(_ value: Double?, factor: Double = 1) -> Int16 {
        guard let value, value.isFinite else { return Self.noValue }
        let scaled = (value * factor).rounded()
        guard scaled >= -32767, scaled <= 32767 else { return Self.noValue }
        return Int16(scaled)
    }

    /// 12-25（需求 5）：协议 flags 位。
    /// bit0 = 圆屏是否显示车辆信息；bit8..15 = 要显示的字段掩码低 8 位。
    var encodedFlags: UInt16 {
        var flags: UInt16 = 1
        flags |= (fieldMask & 0xFF) << 8
        return flags
    }

    func encodedRPM() -> Int16 { scaled(rpm.map(Double.init)) }
    func encodedSpeed() -> Int16 { scaled(speedKph.map(Double.init)) }
    func encodedCoolant() -> Int16 { scaled(coolantC.map(Double.init)) }
    func encodedIntake() -> Int16 { scaled(intakeC.map(Double.init)) }
    func encodedThrottle() -> Int16 { scaled(throttlePct, factor: 10) }
    func encodedLoad() -> Int16 { scaled(loadPct, factor: 10) }
    func encodedMap() -> Int16 { scaled(mapKpa.map(Double.init)) }
    func encodedBattery() -> Int16 { scaled(batteryV, factor: 1000) }
    func encodedFuel() -> Int16 { scaled(fuelPct, factor: 10) }
    func encodedFuelRate() -> Int16 { scaled(fuelRateLph, factor: 10) }
    func encodedAmbient() -> Int16 { scaled(ambientC.map(Double.init)) }
    /// 总里程：u32 直传，超出范围或缺失时给 32 位哨兵。
    func encodedOdometer() -> UInt32 {
        guard let value = odometerKm, value >= 0 else { return Self.noValueU32 }
        let rounded = UInt32(value)
        return rounded == Self.noValueU32 ? Self.noValueU32 : rounded
    }
}

/// OBD-II 故障码（DTC）。只收录常见项，未收录的按标准规则生成通用描述。
struct OBDCode: Hashable, Identifiable {
    let code: String
    let title: String
    let system: String

    var id: String { code }

    var prefix: String {
        guard let first = code.first else { return "" }
        switch first {
        case "P": return "动力总成"
        case "C": return "底盘"
        case "B": return "车身"
        case "U": return "网络"
        default: return "其他"
        }
    }

    static let dictionary: [String: (String, String)] = [
        "P0100": ("进气歧管绝对压力电路", "进气"),
        "P0101": ("进气歧管绝对压力范围/性能", "进气"),
        "P0102": ("进气歧管绝对压力电路低输入", "进气"),
        "P0105": ("燃油轨/燃油压力调节器电路", "燃油"),
        "P0110": ("进气温度传感器电路", "进气"),
        "P0113": ("进气温度传感器电路高输入", "进气"),
        "P0115": ("发动机冷却液温度传感器电路", "冷却"),
        "P0117": ("发动机冷却液温度传感器电路低输入", "冷却"),
        "P0118": ("发动机冷却液温度传感器电路高输入", "冷却"),
        "P0120": ("节气门位置传感器/节气门位置调节器电路 A", "进气"),
        "P0121": ("节气门位置传感器/节气门位置调节器电路 A 性能", "进气"),
        "P0122": ("节气门位置传感器/节气门位置调节器电路 A 低输入", "进气"),
        "P0128": ("冷却液温度低于节温器调节温度", "冷却"),
        "P0130": ("氧传感器电路 Bank 1 传感器 1", "排放"),
        "P0133": ("氧传感器电路 Bank 1 传感器 1 低电压", "排放"),
        "P0134": ("氧传感器电路 Bank 1 传感器 1 无效", "排放"),
        "P0135": ("氧传感器加热器电路 Bank 1 传感器 1", "排放"),
        "P0138": ("氧传感器电路 Bank 2 传感器 2", "排放"),
        "P0171": ("系统过稀（Bank 1）", "燃油"),
        "P0172": ("系统过浓（Bank 1）", "燃油"),
        "P0174": ("系统过稀（Bank 2）", "燃油"),
        "P0175": ("系统过浓（Bank 2）", "燃油"),
        "P0201": ("喷油器电路/输出驱动电路 1", "燃油"),
        "P0300": ("随机/多个气缸失火", "点火"),
        "P0301": ("1 缸失火", "点火"),
        "P0302": ("2 缸失火", "点火"),
        "P0303": ("3 缸失火", "点火"),
        "P0304": ("4 缸失火", "点火"),
        "P0305": ("5 缸失火", "点火"),
        "P0306": ("6 缸失火", "点火"),
        "P0325": ("1 缸失火检测电路", "点火"),
        "P0340": ("凸轮轴位置传感器电路", "点火"),
        "P0401": ("废气再循环流量不足", "排放"),
        "P0411": ("二次空气注入系统流量不正确", "排放"),
        "P0420": ("催化系统效率低于阈值（Bank 1）", "排放"),
        "P0430": ("催化系统效率低于阈值（Bank 2）", "排放"),
        "P0442": ("蒸发排放系统检测到小泄漏", "排放"),
        "P0455": ("蒸发排放系统大泄漏", "排放"),
        "P0456": ("蒸发排放系统极小泄漏", "排放"),
        "P0500": ("车速传感器", "车速"),
        "P0505": ("怠速空气控制系统", "怠速"),
        "P0506": ("怠速空气控制系统 RPM 低于预期", "怠速"),
        "P0507": ("怠速空气控制系统 RPM 高于预期", "怠速"),
        "P0562": ("系统电压低", "电气"),
        "P0563": ("系统电压高", "电气"),
        "P0605": ("内部控制模块 ROM 错误", "控制模块"),
        "P0700": ("变速器控制电路", "变速"),
        "P0715": ("输入/涡轮转速传感器电路", "变速"),
        "P0741": ("变矩器离合器电路性能", "变速"),
        "P1000": ("只读存储器（ROM）错误", "控制模块"),
        "P1101": ("燃油轨压力传感器电路", "燃油"),
        "P1120": ("节气门位置传感器电路", "进气"),
        "P1135": ("氧传感器电路 Bank 1 传感器 1", "排放"),
        "P2002": ("燃油轨压力控制性能", "燃油"),
        "P2003": ("燃油轨压力控制电路", "燃油"),
        "U0100": ("与 ECM/PCM 的通信丢失", "网络"),
        "U0101": ("与 TCM 的通信丢失", "网络"),
        "U0121": ("与 ABS 模块通信丢失", "网络"),
        "U0140": ("与 BCM 通信丢失", "网络"),
        "U0155": ("与仪表板模块通信丢失", "网络"),
        "B0000": ("控制模块故障", "车身"),
        "B1000": ("故障灯请求点亮", "车身"),
        "C0035": ("左前轮速传感器电路", "底盘"),
        "C0040": ("右前轮速传感器电路", "底盘"),
        "C0070": ("右后轮速传感器电路", "底盘"),
        "C0080": ("左后轮速传感器电路", "底盘"),
    ]

    static func describe(_ code: String) -> OBDCode {
        if let hit = dictionary[code] {
            return OBDCode(code: code, title: hit.0, system: hit.1)
        }
        // 未收录的按 SAE J2012 规则给出通用描述，至少说清是哪一类。
        let first = code.first ?? "?"
        let rest = code.dropFirst()
        let numeric = Int(rest) ?? 0
        switch first {
        case "P":
            let area: String
            switch numeric / 1000 {
            case 0: area = "燃油和空气调节系统"
            case 1: area = "燃油和空气调节系统"
            case 2: area = "燃油和空气调节系统"
            case 3: area = "点火系统或排气系统"
            case 4: area = "辅助排放控制"
            case 5: area = "车速、转向或辅助控制"
            case 6: area = "变速器控制"
            case 7: area = "车辆系统"
            case 8: area = "车辆系统"
            default: area = "动力总成控制"
            }
            return OBDCode(code: code, title: "\(area)故障", system: area)
        case "C":
            return OBDCode(code: code, title: "底盘系统故障", system: "底盘")
        case "B":
            return OBDCode(code: code, title: "车身系统故障", system: "车身")
        case "U":
            return OBDCode(code: code, title: "网络通信故障", system: "网络")
        default:
            return OBDCode(code: code, title: "未知故障码", system: "其他")
        }
    }
}

/// 就绪状态监控项（Mode 01 PID 41 的 8 个连续监控位）。
struct OBDReadiness: Equatable {
    /// 故障指示灯（MIL）状态。
    var milOn = false
    /// 每个监控项：名称 + 是否完成。
    var monitors: [OBDReadinessMonitor] = []

    static let monitorNames = [
        "失火监控", "燃料系统监控", "综合部件监控",
        "催化剂监控", "加热催化剂监控", "蒸发系统监控",
        "二次空气系统监控", "氧传感器监控",
    ]

    static let empty = OBDReadiness()
}

/// 单个就绪状态监控项。做成独立类型而不是元组：元组数组没法自动 Equatable。
struct OBDReadinessMonitor: Equatable, Identifiable {
    var name: String
    var complete: Bool

    var id: String { name }
}

/// 车辆基本信息（对应 YMOBD「我的车辆 → 车辆基本信息 / 其他车辆信息」）。
struct VehicleProfile: Codable, Equatable {
    var brand: String = ""
    var model: String = ""
    var year: String = ""
    var fuelType: String = ""
    var vin: String = ""
    /// 通信协议（ELM327 协商出来的）。
    var protocolName: String = ""
    /// 适配器版本。
    var adapterVersion: String = ""
    /// 发动机序列号 / ECU 编号等其它车辆信息。
    var extra: String = ""

    /// `protocol` 是 Swift 关键字，存盘时换个键名，读旧档不受影响。
    enum CodingKeys: String, CodingKey {
        case brand, model, year, fuelType, vin, protocolName, adapterVersion, extra
    }

    var displayName: String {
        let parts = [brand, model].filter { !$0.isEmpty }
        return parts.isEmpty ? "未命名车辆" : parts.joined(separator: " ")
    }

    var isEmpty: Bool {
        brand.isEmpty && model.isEmpty && year.isEmpty && fuelType.isEmpty
            && vin.isEmpty
    }
}

/// 油耗统计（对应 YMOBD 的怠速/行驶/瞬时/平均/长期油耗）。
struct OBDFuelEconomy: Codable, Equatable {
    /// 瞬时油耗 L/h。
    var instantLph: Double = 0
    /// 本次行驶油耗 L/100km。
    var tripL100km: Double = 0
    /// 平均油耗 L/100km（本次 App 运行）。
    var averageL100km: Double = 0
    /// 长期油耗 L/100km（累计落盘）。
    var lifetimeL100km: Double = 0
    /// 怠速油耗 L/h。
    var idleLph: Double = 0
    /// 平均速度 km/h。
    var averageSpeedKph: Double = 0

    /// 累计燃油（升）与累计里程（公里）。
    var totalFuelL: Double = 0
    var totalDistanceKm: Double = 0
    var lifetimeFuelL: Double = 0
    var lifetimeDistanceKm: Double = 0
    var tripFuelL: Double = 0
    var tripDistanceKm: Double = 0
    /// 本次行程计时（秒），用来算平均速度。
    var tripTimeS: Double = 0
    var idleFuelL: Double = 0
    var idleTimeS: Double = 0

    static let empty = OBDFuelEconomy()
}

/// 一辆车一档的持久化档案：车辆信息 + 长期油耗 + 里程。
@MainActor
final class OBDStore {
    private static let profileKey = "MotoGPS.VehicleProfile.v1"
    private static let economyKey = "MotoGPS.OBDFuelEconomy.v1"
    private static let pageKey = "MotoGPS.OBDRoundPageEnabled.v1"
    /// 12-25（需求 5）：圆屏车辆详情要显示哪些字段。
    private static let fieldKey = "MotoGPS.OBDRoundFieldMask.v1"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var profile: VehicleProfile {
        get {
            guard let data = defaults.data(forKey: Self.profileKey),
                  let value = try? JSONDecoder().decode(VehicleProfile.self, from: data)
            else { return VehicleProfile() }
            return value
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.profileKey)
        }
    }

    var economy: OBDFuelEconomy {
        get {
            guard let data = defaults.data(forKey: Self.economyKey),
                  let value = try? JSONDecoder().decode(OBDFuelEconomy.self, from: data)
            else { return OBDFuelEconomy() }
            return value
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.economyKey)
        }
    }

    /// 「在圆屏显示车辆信息」开关。
    var roundPageEnabled: Bool {
        get { defaults.object(forKey: Self.pageKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.pageKey) }
    }

    /// 12-25（需求 5）：圆屏「车辆信息」详情页显示哪些字段（位掩码）。
    var fieldMask: UInt16 {
        get {
            guard let raw = defaults.object(forKey: Self.fieldKey) as? Int else {
                return VehicleField.all
            }
            return UInt16(truncatingIfNeeded: raw)
        }
        set { defaults.set(Int(newValue), forKey: Self.fieldKey) }
    }
}
