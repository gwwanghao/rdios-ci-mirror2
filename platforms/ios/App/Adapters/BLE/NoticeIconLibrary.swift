import UIKit

/// 圆屏通知横幅的应用图标库。
///
/// 插件只在图标变化时携带 PNG，之后同一名 App 的事件只带 CRC。App 一旦重启，
/// 内存缓存就空了，圆屏于是永远没有图标。这里把转换好的 48×48 RGB565A8
/// 按应用名落盘，重启后仍能命中；两者都拿不到时按应用名生成字母色块兜底，
/// 保证每条横幅都有图标。
@MainActor
enum NoticeIconLibrary {
    /// 与协议一致：48×48 小端 RGB565 平面紧接 48×48 alpha 平面。
    static let pixelBytes = 48 * 48 * 3
    private static let maxEntries = 24
    private static var memory: [String: (crc: UInt32, pixels: Data)] = [:]

    /// 取要下发的图标像素。优先级：本次 PNG → 磁盘上同名 App 的相同 CRC →
    /// 磁盘上该 App 的上一次图标 → 按应用名生成的字母色块。
    static func pixels(app: String, png: Data?, crc: UInt32) -> Data? {
        let key = app.trimmingCharacters(in: .whitespacesAndNewlines)
        if let png, let converted = ESP32BLECentral.noticeIconPixels(from: png),
           converted.count == pixelBytes {
            remember(app: key, crc: crc, pixels: converted)
            return converted
        }
        if let cached = cached(app: key) {
            return cached
        }
        guard let fallback = fallbackPixels(app: key) else { return nil }
        // 兜底图标只进内存，不写盘：真图标到位时以真图标为准。
        memory[key] = (crc: crc, pixels: fallback)
        return fallback
    }

    private static func cached(app: String) -> Data? {
        if let entry = memory[app] { return entry.pixels }
        guard let url = fileURL(for: app),
              let raw = try? Data(contentsOf: url),
              raw.count == 6 + app.utf8.count + pixelBytes else { return nil }
        let crc = UInt32(raw[0]) | UInt32(raw[1]) << 8
            | UInt32(raw[2]) << 16 | UInt32(raw[3]) << 24
        let nameLength = Int(raw[4]) | Int(raw[5]) << 8
        guard nameLength == app.utf8.count,
              Data(raw[6..<(6 + nameLength)]) == Data(app.utf8) else { return nil }
        let pixels = Data(raw[(6 + nameLength)...])
        guard pixels.count == pixelBytes else { return nil }
        memory[app] = (crc: crc, pixels: pixels)
        return pixels
    }

    private static func remember(app: String, crc: UInt32, pixels: Data) {
        memory[app] = (crc: crc, pixels: pixels)
        guard !app.isEmpty, let url = fileURL(for: app) else { return }
        var raw = Data([UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF),
                        UInt8((crc >> 16) & 0xFF), UInt8((crc >> 24) & 0xFF)])
        let name = [UInt8](app.utf8)
        raw.append(UInt8(name.count & 0xFF))
        raw.append(UInt8((name.count >> 8) & 0xFF))
        raw.append(contentsOf: name)
        raw.append(pixels)
        try? raw.write(to: url, options: .atomic)
        prune()
    }

    private static var root: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        // 目录名带 v2：旧版把图标行序翻反落了盘，换目录直接作废旧缓存。
        let url = base.appendingPathComponent("MotoNoticeIcons2", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func fileURL(for app: String) -> URL? {
        let digest = ESP32BLECentral.crc32(Data(app.utf8))
        return root?.appendingPathComponent(
            String(format: "icon-%08x.bin", digest)
        )
    }

    /// 只保留最近使用的若干个 App 图标，避免长时间使用后目录无限增长。
    private static func prune() {
        guard let root, let items = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ), items.count > maxEntries else { return }
        let sorted = items.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return lhs > rhs
        }
        for url in sorted.dropFirst(maxEntries) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 兜底图标：圆角色块 + 应用名首字。色相由应用名的 CRC32 决定，
    /// 同一个 App 每次生成的图案完全一致。
    private static func fallbackPixels(app: String) -> Data? {
        let side: CGFloat = 48
        let glyph = fallbackGlyph(app)
        let palette: [UIColor] = [
            UIColor(red: 0.18, green: 0.44, blue: 0.92, alpha: 1),
            UIColor(red: 0.89, green: 0.33, blue: 0.23, alpha: 1),
            UIColor(red: 0.12, green: 0.62, blue: 0.42, alpha: 1),
            UIColor(red: 0.71, green: 0.46, blue: 0.16, alpha: 1),
            UIColor(red: 0.42, green: 0.31, blue: 0.69, alpha: 1),
            UIColor(red: 0.17, green: 0.48, blue: 0.55, alpha: 1),
        ]
        let tint = palette[Int(ESP32BLECentral.crc32(Data(app.utf8)) % UInt32(palette.count))]
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side), format: format
        )
        let image = renderer.image { _ in
            let rect = CGRect(x: 0, y: 0, width: side, height: side)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: side * 0.225)
            tint.setFill()
            path.fill()
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let font = UIFont.systemFont(ofSize: 24, weight: .semibold)
            let text = NSAttributedString(string: glyph, attributes: [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: style,
            ])
            let textSize = text.size()
            text.draw(in: CGRect(
                x: 0,
                y: (side - textSize.height) / 2,
                width: side,
                height: textSize.height
            ))
        }
        guard let png = image.pngData() else { return nil }
        return ESP32BLECentral.noticeIconPixels(from: png)
    }

    private static func fallbackGlyph(_ app: String) -> String {
        let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scalar = trimmed.unicodeScalars.first(where: {
            $0 != " " && !CharacterSet.newlines.contains($0)
        }) else { return "信" }
        let letter = String(Character(scalar))
        return letter.lowercased().range(of: "[a-z]", options: .regularExpression) != nil
            ? letter.uppercased() : letter
    }
}
