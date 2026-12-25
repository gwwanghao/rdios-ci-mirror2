import Foundation
import MotoNavigationCore

/// 圆屏天气页的一份快照，字段与 BLE 0x26 `WeatherInfo` 一一对应。
/// 天气码沿用固件侧 `weather_cond_t`：0 未知 / 1 晴 / 2 多云 / 3 阴 / 4 雨 / 5 雪 / 6 雷。
struct RoundWeatherSnapshot: Equatable {
    /// 缺失温度的哨兵，和 ble_protocol 的 kWeatherNoValue 一致；固件按 120 以上留空。
    static let noValue = 127

    var cond = 0
    var tempC = RoundWeatherSnapshot.noValue
    var feelsC = RoundWeatherSnapshot.noValue
    var highC = RoundWeatherSnapshot.noValue
    var lowC = RoundWeatherSnapshot.noValue
    var city = ""
    /// 抓取成功的时刻，用来算下发给圆屏的数据年龄。
    var fetchedAt = Date()

    var ageSeconds: Int {
        Int(Date().timeIntervalSince(fetchedAt).rounded())
    }
}

enum WeatherServiceError: LocalizedError {
    case missingKey
    case invalidEndpoint
    case invalidResponse
    case noAdcode
    case noLiveWeather
    case api(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .missingKey: return "未配置高德 Web 服务 Key"
        case .invalidEndpoint: return "天气接口地址无效"
        case .invalidResponse: return "天气接口返回异常"
        case .noAdcode: return "定位无法解析到城市编码"
        case .noLiveWeather: return "该城市暂无实时天气"
        case .api(let code, let message): return "高德天气：\(message)（\(code)）"
        }
    }
}

/// 直接走高德 Web 服务：逆地理编码拿到 6 位 adcode，再取实况 + 预报。
/// 和 AmapDirectPlaceProvider 一样用骑手自己的 Key，不经过任何中转服务器。
final class WeatherService: @unchecked Sendable {
    /// 圆屏没有天气源，靠手机定时补推；15 分钟和高德实况的更新周期对齐。
    static let refreshInterval: TimeInterval = 15 * 60
    /// 和 ble_protocol 的 kMaxWeatherCityBytes 保持一致。
    static let maximumCityBytes = 23
    /// 高德实况里的城市名可能带"市/区"，圆屏一行放不下太长，按字节裁。
    private static func fitCity(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("市"), text.count > 3 { text.removeLast() }
        var out = ""
        var used = 0
        for ch in text {
            let bytes = Array(String(ch).utf8).count
            guard used + bytes <= maximumCityBytes else { break }
            out.append(ch)
            used += bytes
        }
        return out
    }

    private let lock = NSLock()
    private var apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func updateKey(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        apiKey = key
    }

    private var currentKey: String {
        lock.lock()
        defer { lock.unlock() }
        return apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 三步：regeo → adcode，实况 → 天气码/温度/湿度，预报 → 今日最高最低。
    /// 预报失败不影响整页：缺的字段按哨兵值下发，圆屏会留空。
    func fetch(near location: WGS84Point) async throws -> RoundWeatherSnapshot {
        guard location.isValid else { throw WeatherServiceError.noAdcode }
        let (adcode, cityName) = try await resolveAdcode(for: location)
        let live = try await request(endpoint: "https://restapi.amap.com/v3/weather/weatherInfo",
                                     query: ["city": adcode, "extensions": "base"])
        guard let row = firstRow(in: live, key: "lives") else {
            throw WeatherServiceError.noLiveWeather
        }
        let weatherText = stringValue(in: row, key: "weather")
        guard let temp = intValue(in: row, key: "temperature") else {
            throw WeatherServiceError.noLiveWeather
        }

        var snapshot = RoundWeatherSnapshot()
        snapshot.cond = Self.conditionCode(for: weatherText ?? "")
        snapshot.tempC = Self.clampTemperature(temp)
        snapshot.feelsC = Self.apparentTemperature(celsius: temp,
                                                  humidityPercent: intValue(in: row, key: "humidity"))
        // 高德的城市名有时是空数组，退回到 regeo 的区县名。
        let city = stringValue(in: row, key: "city") ?? cityName
        snapshot.city = Self.fitCity(city ?? "")
        snapshot.fetchedAt = Date()

        if let forecast = try? await request(
            endpoint: "https://restapi.amap.com/v3/weather/weatherInfo",
            query: ["city": adcode, "extensions": "all"]
        ), let cast = (forecast["forecasts"] as? [[String: Any]])?.first,
           let day = intValue(in: cast, key: "day_temp"),
           let night = intValue(in: cast, key: "night_temp") {
            snapshot.highC = Self.clampTemperature(max(day, night))
            snapshot.lowC = Self.clampTemperature(min(day, night))
        }
        return snapshot
    }

    /// 高德按 GCJ-02 收录坐标，所以先把手机定位转成火星坐标再查 adcode。
    private func resolveAdcode(for location: WGS84Point) async throws -> (String, String?) {
        let gcj = ChinaCoordinateTransform.wgs84ToGCJ02(location)
        let payload = try await request(
            endpoint: "https://restapi.amap.com/v3/geocode/regeo",
            query: [
                "location": String(format: "%.6f,%.6f", gcj.longitudeDeg, gcj.latitudeDeg),
                "extensions": "base",
            ]
        )
        guard let regeo = payload["regeocode"] as? [String: Any] else {
            throw WeatherServiceError.noAdcode
        }
        guard let component = regeo["addressComponent"] as? [String: Any] else {
            throw WeatherServiceError.noAdcode
        }
        let adcode = stringValue(in: component, key: "adcode")
        guard let adcode, adcode.count == 6, adcode.allSatisfy({ $0.isNumber }) else {
            throw WeatherServiceError.noAdcode
        }
        // 直辖市下 city 是空数组，退到 district；再退到 province。
        let city = [stringValue(in: component, key: "city"),
                    stringValue(in: component, key: "district"),
                    stringValue(in: component, key: "province")]
            .compactMap { $0 }
            .first
        return (adcode, city)
    }

    private func request(endpoint: String,
                         query: [String: String]) async throws -> [String: Any] {
        let key = currentKey
        guard !key.isEmpty else { throw WeatherServiceError.missingKey }
        guard var components = URLComponents(string: endpoint) else {
            throw WeatherServiceError.invalidEndpoint
        }
        var items = [URLQueryItem(name: "key", value: key)]
        for (name, value) in query.sorted(by: { $0.key < $1.key }) {
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items
        guard let url = components.url, url.scheme == "https" else {
            throw WeatherServiceError.invalidEndpoint
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw WeatherServiceError.invalidResponse
        }
        // 高德的字段会在全是空值时返回 []，用 Codable 反而要写一堆容错，
        // 这里直接按字典取，缺字段就当没有。
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeatherServiceError.invalidResponse
        }
        guard stringValue(in: payload, key: "status") == "1" else {
            throw WeatherServiceError.api(
                code: stringValue(in: payload, key: "infocode") ?? "UNKNOWN",
                message: stringValue(in: payload, key: "info") ?? "高德天气接口失败"
            )
        }
        return payload
    }

    /// 高德的列表字段没有数据时会回 []，只取第一项字典。
    private func firstRow(in payload: [String: Any], key: String) -> [String: Any]? {
        (payload[key] as? [[String: Any]])?.first
    }

    private func stringValue(in dictionary: [String: Any], key: String) -> String? {
        guard let raw = dictionary[key] else { return nil }
        if let number = raw as? NSNumber { return number.stringValue }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private func intValue(in dictionary: [String: Any], key: String) -> Int? {
        guard let raw = dictionary[key] else { return nil }
        if let number = raw as? NSNumber { return number.intValue }
        guard let text = raw as? String else { return nil }
        // 高德在部分海域/无人区会回 "-"。
        return Int(text.trimmingCharacters(in: .whitespaces))
    }

    /// 温度在 BLE 里是 i8 原样往返，缺失哨兵是 127；把外部接口的值钳到
    /// -60..119，既不会和哨兵撞车，也不会在补码转换里翻成别的数。
    static func clampTemperature(_ value: Int) -> Int {
        min(119, max(-60, value))
    }

    /// 高德实况是中文描述，圆屏只有 6 个矢量图标，按关键字归类。
    /// 顺序有意义：雷阵雨、雨夹雪这类要先落到更强的天气码上。
    static func conditionCode(for text: String) -> Int {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return 0 }
        if value.contains("雷") || value.contains("强对流") { return 6 }
        if value.contains("雪") || value.contains("冰雹") { return 5 }
        if value.contains("雨") { return 4 }
        if value.contains("云") { return 2 }
        if value.contains("阴") || value.contains("雾") || value.contains("霾")
            || value.contains("沙") || value.contains("尘") { return 3 }
        if value.contains("晴") { return 1 }
        return 0
    }

    /// 高德不给体感温度，用澳洲体感温度公式（Steadman 简化式）从湿度反推：
    /// AT = T + 0.33e − 0.70v − 4.00，e 是水面饱和水汽压增量。风速取 2 m/s 的
    /// 常量，够圆屏显示个"体感 X°"的量级，不做逐小时风场的精度承诺。
    static func apparentTemperature(celsius: Int, humidityPercent: Int?) -> Int {
        guard let humidity = humidityPercent, humidity >= 0, humidity <= 100 else {
            return RoundWeatherSnapshot.noValue
        }
        let t = Double(celsius)
        let saturation = 6.105 * exp(17.27 * t / (237.7 + t))
        let vapour = (Double(humidity) / 100.0) * saturation
        let apparent = t + 0.33 * vapour - 0.70 * 2.0 - 4.0
        return Int(min(119.0, max(-60.0, apparent.rounded())))
    }
}
