import Foundation

public enum AmapKeyError: LocalizedError {
    case invalidKey

    public var errorDescription: String? {
        "请填写有效的高德 Web 服务 Key（32 位字母或数字，不含空格）。"
    }
}

public enum AmapKeyConfiguration {
    public static let defaultsKey = "MotoGPS.AmapKey.v1"

    public static func normalizedKey(_ input: String) -> String? {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16 ... 64).contains(key.count),
              key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return key
    }

    public static func resolvedKey(defaults: UserDefaults = .standard, bundledKey: String?) -> String? {
        if let saved = defaults.string(forKey: defaultsKey), let key = normalizedKey(saved) {
            return key
        }
        return bundledKey.flatMap(normalizedKey)
    }

    @discardableResult
    public static func save(_ key: String, defaults: UserDefaults = .standard) throws -> String {
        guard let normalized = normalizedKey(key) else { throw AmapKeyError.invalidKey }
        defaults.set(normalized, forKey: defaultsKey)
        return normalized
    }
}
