import AVFoundation
import Foundation
import UIKit

/// 手机端保存的自定义资产：图标组（最多 3 组 × 6 个入口图标）与表情视频（3 槽）。
///
/// 图标组：每组含 6 张 200×200 静态 RGB565 图，对应 设置/音乐/导航/等待链接/天气/车辆信息。
/// 组内每个槽可单独上传；一组准备好后整体推送到圆屏（selected=1 表示当前应用组）。
/// 表情视频：3 个槽，每个是一段不超过 5 秒视频抽出的 128×128 RGB565 帧序列
/// （50 帧 @ 10fps），圆屏播放时整层放大铺满 466 的圆
/// （协议 kCustomAssetFaceSide / kCustomAssetMaxFrames）。
///
/// 帧数据、预览图与视频原件落在 Application Support，元信息存 UserDefaults，
/// 结构与 CarouselStore 一致，抽帧直接复用 CarouselStore.rgb565/renderVideoFrames。
enum CustomAssetStore {
    static let iconSlotNames = ["设置", "音乐", "导航", "等待链接", "天气", "车辆信息"]
    static let iconSlotCount = 6       // 设置/音乐/导航/等待链接/天气/车辆信息
    static let groupCount = 3          // 最多预上传 3 组图标
    static let faceCount = 3           // 表情页 3 段视频

    private static var root: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else {
            return nil
        }
        let url = base.appendingPathComponent("CustomAssets", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func iconDirectory(group: Int, slot: Int) -> URL? {
        guard let root, group >= 0, group < groupCount,
              slot >= 0, slot < iconSlotCount else { return nil }
        let url = root.appendingPathComponent("icon_g\(group)_s\(slot)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func faceDirectory(_ slot: Int) -> URL? {
        guard let root, slot >= 0, slot < faceCount else { return nil }
        let url = root.appendingPathComponent("face\(slot)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 图标组

    /// 某组某槽是否已有自定义图标。
    static func hasIcon(group: Int, slot: Int) -> Bool {
        guard let dir = iconDirectory(group: group, slot: slot) else { return false }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("frame.rgb565").path)
    }

    static func iconFrames(group: Int, slot: Int) -> Data? {
        guard let dir = iconDirectory(group: group, slot: slot) else { return nil }
        return try? Data(contentsOf: dir.appendingPathComponent("frame.rgb565"))
    }

    static func iconPreview(group: Int, slot: Int) -> UIImage? {
        guard let dir = iconDirectory(group: group, slot: slot) else { return nil }
        return UIImage(contentsOfFile: dir.appendingPathComponent("preview.jpg").path)
    }

    /// 保存一组里某个槽的静态图标（单帧 200×200 RGB565）。
    static func saveIcon(group: Int, slot: Int, frames: Data, preview: UIImage) {
        guard let dir = iconDirectory(group: group, slot: slot) else { return }
        try? frames.write(to: dir.appendingPathComponent("frame.rgb565"), options: .atomic)
        if let jpeg = preview.jpegData(compressionQuality: 0.9) {
            try? jpeg.write(to: dir.appendingPathComponent("preview.jpg"), options: .atomic)
        }
    }

    static func clearIcon(group: Int, slot: Int) {
        guard let dir = iconDirectory(group: group, slot: slot) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// 一组是否至少上传了一个图标。
    static func groupHasAny(_ group: Int) -> Bool {
        (0 ..< iconSlotCount).contains { hasIcon(group: group, slot: $0) }
    }

    static func clearGroup(_ group: Int) {
        for slot in 0 ..< iconSlotCount { clearIcon(group: group, slot: slot) }
    }

    /// 当前选中的图标组编号（推送到圆屏的组）。
    static var selectedGroup: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: "rounddisplay.CustomAssetSelectedGroup")
            return min(max(value, 0), groupCount - 1)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0), groupCount - 1),
                                      forKey: "rounddisplay.CustomAssetSelectedGroup")
        }
    }

    // MARK: - 表情视频

    struct FaceInfo: Equatable {
        var frameCount: Int
        var frameMs: UInt16
        /// 这批帧的边长：新素材 128，存下来的旧素材可能是 160 或 200。固件三档都认
        /// （按 total_bytes/frame_count 反推），下发时照原样推，不必让用户重选视频。
        var side: Int
    }

    static func faceInfo(_ slot: Int) -> FaceInfo? {
        guard let dir = faceDirectory(slot),
              let frames = try? Data(contentsOf: dir.appendingPathComponent("frames.rgb565")),
              let saved = UserDefaults.standard.dictionaryRepresentation()[
                  faceKey(slot)] as? [String: Any],
              let count = saved["frames"] as? Int,
              // 上一代 App 存盘时没有 side 字段，缺省按 200 处理；其它值说明几何
              // 已经不在固件认的两档里，按旧槽作废处理（返回 nil 就不下发）。
              let side = storedFaceSide(saved["side"]),
              frames.count >= side * side * 2 else { return nil }
        let frameBytes = side * side * 2
        // 表情槽的字节上限是协议 kCustomAssetMaxBytes：200×200 只能装 20 帧，
        // 超出的部分固件会整段拒收，所以这里先裁到能装下的帧数。
        let cap = max(1, maxFacePushBytes / frameBytes)
        return FaceInfo(frameCount: min(count, frames.count / frameBytes, cap),
                        frameMs: UInt16(saved["ms"] as? Int ?? 0),
                        side: side)
    }

    /// 下发用的帧数据：按 FaceInfo 的帧数裁到整帧边界（旧槽可能存了超容量的帧）。
    static func facePushData(_ slot: Int) -> Data? {
        guard let info = faceInfo(slot), let frames = faceFrames(slot) else { return nil }
        let bytes = info.frameCount * info.side * info.side * 2
        guard bytes > 0, frames.count >= bytes else { return nil }
        return frames.prefix(bytes)
    }

    private static func storedFaceSide(_ raw: Any?) -> Int? {
        guard let value = raw as? Int else { return legacyFaceSide }
        return value == faceSide || value == midFaceSide || value == legacyFaceSide
            ? value : nil
    }

    static func faceFrames(_ slot: Int) -> Data? {
        guard let dir = faceDirectory(slot) else { return nil }
        return try? Data(contentsOf: dir.appendingPathComponent("frames.rgb565"))
    }

    static func facePreview(_ slot: Int) -> UIImage? {
        guard let dir = faceDirectory(slot) else { return nil }
        return UIImage(contentsOfFile: dir.appendingPathComponent("preview.jpg").path)
    }

    static func faceVideoURL(_ slot: Int) -> URL? {
        guard let dir = faceDirectory(slot) else { return nil }
        let url = dir.appendingPathComponent("clip.mov")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func saveFace(slot: Int, frames: Data, preview: UIImage,
                         video: Data?, frameCount: Int, frameMs: UInt16) {
        guard let dir = faceDirectory(slot) else { return }
        try? frames.write(to: dir.appendingPathComponent("frames.rgb565"), options: .atomic)
        if let jpeg = preview.jpegData(compressionQuality: 0.9) {
            try? jpeg.write(to: dir.appendingPathComponent("preview.jpg"), options: .atomic)
        }
        let movie = dir.appendingPathComponent("clip.mov")
        if let video {
            try? video.write(to: movie, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: movie)
        }
        UserDefaults.standard.set([
            "frames": frameCount,
            "ms": Int(frameMs),
            "side": faceSide,
        ], forKey: faceKey(slot))
    }

    static func clearFace(_ slot: Int) {
        guard let dir = faceDirectory(slot) else { return }
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removeObject(forKey: faceKey(slot))
    }

    private static func faceKey(_ slot: Int) -> String { "rounddisplay.CustomFaceSlot\(slot)" }

    /// 表情帧是 128×128（协议 kCustomAssetFaceSide）。表情槽的字节预算是死的
    /// 1,638,400 B，「边长 × 帧数」只能二选一：160 装 32 帧（6.4fps）、128 装 50 帧
    /// （10fps）。圆屏本来就是整层放大重绘，卡顿感主要来自帧间隔而不是清晰度，
    /// 所以这一轮用 156ms → 100ms 换 3.64 倍放大。
    static let faceSide = 128
    static let faceFrameBytes = faceSide * faceSide * 2   // 32768 B/帧
    static let faceFPS = 10.0
    static let maxFaceFrames = 50
    /// 上一代 App 的表情是 160×160，再上一代是 200×200（和图标同尺寸）。固件三档几何
    /// 都认，旧素材不用重新选视频就能直接下发；新渲染一律按 128 走。
    static let midFaceSide = 160
    static let legacyFaceSide = 200
    static let midFaceFrameBytes = midFaceSide * midFaceSide * 2      // 51200 B/帧
    static let legacyFaceFrameBytes = legacyFaceSide * legacyFaceSide * 2  // 80000 B/帧
    /// 单个表情槽能收下的字节上限 = 协议 kCustomAssetMaxBytes（50 × 128×128×2）。
    /// 旧几何换算下来是 160→32 帧、200→20 帧，超出部分固件会整段拒收，所以下发前先裁。
    static let maxFacePushBytes = faceFrameBytes * maxFaceFrames  // 1638400

    static func renderFaceFrames(url: URL, start: Double, window: Double) async throws
        -> (frames: Data, preview: UIImage, frameCount: Int, frameMs: UInt16) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        let step = 1.0 / faceFPS
        let count = max(1, min(maxFaceFrames, Int((window * faceFPS).rounded())))
        let intervalMs = UInt16((1000.0 / faceFPS).rounded())
        var data = Data(capacity: count * faceFrameBytes)
        var preview: UIImage?
        for index in 0 ..< count {
            let time = CMTime(seconds: start + Double(index) * step,
                              preferredTimescale: 600)
            let cgImage = try generator.copyCGImage(at: time, actualTime: nil)
            if preview == nil { preview = UIImage(cgImage: cgImage) }
            guard let frame = CarouselStore.rgb565(from: cgImage,
                                                   dimension: faceSide) else {
                throw BLECustomAssetError.failed("视频帧转换失败，请换一段视频。")
            }
            data.append(frame)
        }
        guard let preview else {
            throw BLECustomAssetError.failed("无法读取这段视频，请换一段。")
        }
        return (data, preview, count, intervalMs)
    }
}
