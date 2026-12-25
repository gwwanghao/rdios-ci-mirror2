import AVFoundation
import AVKit
import PhotosUI
import SwiftUI
import UIKit

/// 照片/视频轮播：最多 5 个槽位，照片或视频（视频最多 5 秒，App 端自由剪裁）。
/// 视频在手机上预渲染成 4fps 的 200×200 RGB565 帧序列推给圆屏，圆屏只做播放。
enum CarouselTransitionOption: Int, CaseIterable, Identifiable {
    case none = 0
    case fade = 1
    case slide = 2
    case zoom = 3

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .none: return "无"
        case .fade: return "淡入"
        case .slide: return "滑动"
        case .zoom: return "缩放"
        }
    }

    var bleValue: MotoBLECarouselTransition {
        MotoBLECarouselTransition(rawValue: UInt8(rawValue)) ?? .fade
    }
}

struct CarouselSlotInfo: Equatable {
    var isVideo: Bool
    var frameCount: Int
    var frameMs: UInt16
}

enum CarouselStore {
    static let count = 5
    static let side = 200
    static let frameBytes = side * side * 2
    /// 视频帧率 4fps，5 秒 = 20 帧；协议上限 26 帧。
    static let videoFPS = 4
    static let maxVideoSeconds = 5.0
    static let maxFrames = 26

    private static var root: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else {
            return nil
        }
        let url = base.appendingPathComponent("CarouselSlots", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func directory(_ slot: Int) -> URL? {
        guard let root, slot >= 0, slot < count else { return nil }
        let url = root.appendingPathComponent("slot\(slot)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func info(_ slot: Int) -> CarouselSlotInfo? {
        guard let directory = directory(slot),
              let frames = try? Data(contentsOf: directory.appendingPathComponent("frames.rgb565")),
              frames.count >= frameBytes else { return nil }
        let defaults = UserDefaults.standard
        guard let saved = defaults.dictionaryRepresentation()[key(slot)] as? [String: Any],
              let isVideo = saved["video"] as? Bool,
              let frameCount = saved["frames"] as? Int else { return nil }
        return CarouselSlotInfo(isVideo: isVideo,
                                frameCount: min(frameCount, frames.count / frameBytes),
                                frameMs: UInt16(saved["ms"] as? Int ?? 0))
    }

    static func frames(_ slot: Int) -> Data? {
        guard let directory = directory(slot) else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent("frames.rgb565"))
    }

    static func preview(_ slot: Int) -> UIImage? {
        guard let directory = directory(slot) else { return nil }
        return UIImage(contentsOfFile: directory.appendingPathComponent("preview.jpg").path)
    }

    static func videoURL(_ slot: Int) -> URL? {
        guard let directory = directory(slot), info(slot)?.isVideo == true else { return nil }
        let url = directory.appendingPathComponent("clip.mov")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func save(slot: Int, frames: Data, preview: UIImage,
                     video: Data?, isVideo: Bool, frameCount: Int, frameMs: UInt16) {
        guard let directory = directory(slot) else { return }
        try? frames.write(to: directory.appendingPathComponent("frames.rgb565"), options: .atomic)
        if let jpeg = preview.jpegData(compressionQuality: 0.9) {
            try? jpeg.write(to: directory.appendingPathComponent("preview.jpg"), options: .atomic)
        }
        let movie = directory.appendingPathComponent("clip.mov")
        if let video {
            try? video.write(to: movie, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: movie)
        }
        UserDefaults.standard.set([
            "video": isVideo,
            "frames": frameCount,
            "ms": Int(frameMs),
        ], forKey: key(slot))
        ESP32BLECentral.bumpCarouselToken()
    }

    static func clear(_ slot: Int) {
        guard let directory = directory(slot) else { return }
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removeObject(forKey: key(slot))
        ESP32BLECentral.bumpCarouselToken()
    }

    static var transition: CarouselTransitionOption {
        get {
            CarouselTransitionOption(rawValue: UserDefaults.standard.integer(
                forKey: "rounddisplay.CarouselTransition")) ?? .fade
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "rounddisplay.CarouselTransition")
            ESP32BLECentral.bumpCarouselToken()
        }
    }

    private static func key(_ slot: Int) -> String { "rounddisplay.CarouselSlot\(slot)" }

    /// 把一张 CGImage 居中裁成 dimension×dimension 并转成小端 RGB565（左上原点）。
    /// 默认按轮播的 200 边长；表情视频走 160（协议 kCustomAssetFaceSide）。
    static func rgb565(from cgImage: CGImage,
                       dimension: Int = CarouselStore.side) -> Data? {
        var rgba = [UInt8](repeating: 0, count: dimension * dimension * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              rgba.withUnsafeMutableBytes({
                  guard let base = $0.baseAddress else { return false }
                  let context = CGContext(data: base,
                                          width: dimension,
                                          height: dimension,
                                          bitsPerComponent: 8,
                                          bytesPerRow: dimension * 4,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                  guard let context else { return false }
                  context.interpolationQuality = .medium
                  // aspect-fill 居中
                  let scale = max(CGFloat(dimension) / CGFloat(cgImage.width),
                                  CGFloat(dimension) / CGFloat(cgImage.height))
                  let width = CGFloat(cgImage.width) * scale
                  let height = CGFloat(cgImage.height) * scale
                  context.draw(cgImage, in: CGRect(x: (CGFloat(dimension) - width) / 2,
                                                   y: (CGFloat(dimension) - height) / 2,
                                                   width: width, height: height))
                  return true
              }) else { return nil }
        var data = Data(count: dimension * dimension * 2)
        data.withUnsafeMutableBytes { output in
            guard let destination = output.bindMemory(to: UInt16.self).baseAddress else { return }
            for index in 0 ..< (dimension * dimension) {
                let r = UInt16(rgba[index * 4]) >> 3
                let g = UInt16(rgba[index * 4 + 1]) >> 2
                let b = UInt16(rgba[index * 4 + 2]) >> 3
                destination[index] = (r << 11) | (g << 5) | b
            }
        }
        return data
    }

    /// 把视频 [start, start + window] 按 videoFPS 采样成 RGB565 帧序列。
    static func renderVideoFrames(url: URL, start: Double, window: Double) async throws
        -> (frames: Data, preview: UIImage, frameCount: Int, frameMs: UInt16) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        let step = 1.0 / Double(videoFPS)
        let count = max(1, min(maxFrames, Int((window * Double(videoFPS)).rounded())))
        var data = Data(capacity: count * frameBytes)
        var preview: UIImage?
        for index in 0 ..< count {
            let time = CMTime(seconds: start + Double(index) * step, preferredTimescale: 600)
            let cgImage = try generator.copyCGImage(at: time, actualTime: nil)
            if preview == nil {
                preview = UIImage(cgImage: cgImage)
            }
            guard let frame = rgb565(from: cgImage) else {
                throw BLECarouselError.failed("视频帧转换失败，请换一段视频。")
            }
            data.append(frame)
        }
        guard let preview else {
            throw BLECarouselError.failed("无法读取这段视频，请换一段。")
        }
        return (data, preview, count, UInt16(1000 / videoFPS))
    }
}

/// 照片/视频选择与剪裁入口。
struct CarouselAssetPicker: View {
    let slot: Int
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var item: PhotosPickerItem?
    @State private var photo: UIImage?
    @State private var videoURL: URL?
    @State private var isVideo = false
    @State private var loadFailed = false
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("正在读取…")
                } else if let videoURL {
                    CarouselVideoTrimView(videoURL: videoURL) { frames, preview, count, ms, clip in
                        CarouselStore.save(slot: slot, frames: frames, preview: preview,
                                           video: clip, isVideo: true,
                                           frameCount: count, frameMs: ms)
                        onSaved()
                        dismiss()
                    }
                } else if let photo {
                    CarouselPhotoCropView(image: photo) { frames, preview in
                        CarouselStore.save(slot: slot, frames: frames, preview: preview,
                                           video: nil, isVideo: false,
                                           frameCount: 1, frameMs: 0)
                        onSaved()
                        dismiss()
                    }
                } else {
                    VStack(spacing: 18) {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 56, weight: .light))
                            .foregroundStyle(Moto.inkSecondary)
                        Text("选择照片或不超过 5 秒的视频片段")
                            .font(.subheadline)
                            .foregroundStyle(Moto.inkSecondary)
                            .multilineTextAlignment(.center)
                        PhotosPicker(selection: $item,
                                     matching: .any(of: [.images, .videos])) {
                            Text("从相册选择")
                                .fontWeight(.semibold)
                                .padding(.horizontal, 22)
                                .frame(minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Moto.ink)
                        if loadFailed {
                            Text("无法读取这个文件，请换一张照片或一段视频。")
                                .font(.footnote)
                                .foregroundStyle(Moto.critical)
                        }
                        Text("视频会按 4 帧/秒抽帧并发到圆屏播放，可在下一步自由剪裁起点与范围。")
                            .font(.caption2)
                            .foregroundStyle(Moto.inkTertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                }
            }
            .navigationTitle("轮播槽位 \(slot + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .onChange(of: item) { newItem in
            guard let newItem else { return }
            loadFailed = false
            isLoading = true
            Task {
                defer { isLoading = false }
                guard let data = try? await newItem.loadTransferable(type: Data.self) else {
                    loadFailed = true
                    return
                }
                if newItem.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension("mov")
                    do {
                        try data.write(to: url, options: .atomic)
                        videoURL = url
                    } catch {
                        loadFailed = true
                    }
                } else if let loaded = UIImage(data: data) {
                    photo = loaded
                } else {
                    loadFailed = true
                }
            }
        }
    }
}

/// 照片自由剪裁：拖动 + 双指缩放，圆圈内为圆屏可见区域。
private struct CarouselPhotoCropView: View {
    let image: UIImage
    let onConfirm: (Data, UIImage) -> Void

    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            let side = max(120, min(proxy.size.width - 48, proxy.size.height - 180))
            VStack(spacing: 16) {
                Text("拖动和双指缩放，圆圈内为圆屏可见区域")
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)

                ZStack {
                    Color.black
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: side, height: side)
                        .scaleEffect(scale)
                        .offset(offset)
                }
                .frame(width: side, height: side)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 2))
                .contentShape(Circle())
                .gesture(DragGesture()
                    .onChanged { value in
                        offset = CGSize(width: baseOffset.width + value.translation.width,
                                        height: baseOffset.height + value.translation.height)
                    }
                    .onEnded { _ in baseOffset = offset })
                .simultaneousGesture(MagnificationGesture()
                    .onChanged { value in
                        scale = min(4, max(1, baseScale * value))
                    }
                    .onEnded { _ in
                        baseScale = scale
                        baseOffset = offset
                    })

                Button {
                    render(side: side)
                } label: {
                    Text("使用这张图片")
                        .fontWeight(.semibold)
                        .frame(maxWidth: 260, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(Moto.ink)

                Text("照片会按 200 × 200 保存为轮播画面。")
                    .font(.caption2)
                    .foregroundStyle(Moto.inkTertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 12)
        }
    }

    private func render(side: CGFloat) {
        guard side > 0, image.size.width > 0, image.size.height > 0 else { return }
        let dimension = CGFloat(CarouselStore.side)
        let ratio = dimension / side
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: dimension, height: dimension),
                                               format: format)
        let rendered = renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: dimension, height: dimension))
            let fill = max(dimension / image.size.width, dimension / image.size.height)
            let drawScale = fill * scale
            let width = image.size.width * drawScale
            let height = image.size.height * drawScale
            var x = dimension / 2 + offset.width * ratio - width / 2
            var y = dimension / 2 + offset.height * ratio - height / 2
            if width >= dimension { x = min(0, max(dimension - width, x)) }
            if height >= dimension { y = min(0, max(dimension - height, y)) }
            image.draw(in: CGRect(x: x, y: y, width: width, height: height))
        }
        guard let cgImage = rendered.cgImage,
              let data = CarouselStore.rgb565(from: cgImage) else { return }
        onConfirm(data, rendered)
    }
}

/// 视频剪裁：拖动起点滑杆选择最多 5 秒的窗口，循环预览。
private struct CarouselVideoTrimView: View {
    let videoURL: URL
    let onConfirm: (Data, UIImage, Int, UInt16, Data?) -> Void

    @State private var duration: Double = 0
    @State private var start: Double = 0
    @State private var isRendering = false
    @State private var failed = false

    private var window: Double { min(CarouselStore.maxVideoSeconds, max(0.25, duration - start)) }

    var body: some View {
        VStack(spacing: 16) {
            Text("拖动滑杆选择起点，截取最多 5 秒片段")
                .font(.footnote)
                .foregroundStyle(Moto.inkSecondary)

            CarouselLoopingVideo(url: videoURL)
                .frame(width: 240, height: 240)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 2))

            if duration > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    Slider(value: Binding(
                        get: { start },
                        set: { start = min($0, max(0, duration - 0.25)) }
                    ), in: 0 ... max(0.001, duration - 0.25))
                    .tint(Moto.ink)
                    HStack {
                        Text("起点 \(String(format: "%.1f", start))s")
                        Spacer()
                        Text("片段 \(String(format: "%.1f", window))s · 约 \(Int((window * Double(CarouselStore.videoFPS)).rounded())) 帧")
                    }
                    .font(.caption)
                    .foregroundStyle(Moto.inkSecondary)
                }
                .padding(.horizontal, 28)

                Button {
                    guard !isRendering else { return }
                    isRendering = true
                    Task {
                        do {
                            let clip = try? Data(contentsOf: videoURL)
                            let result = try await CarouselStore.renderVideoFrames(
                                url: videoURL, start: start, window: window)
                            onConfirm(result.frames, result.preview,
                                      result.frameCount, result.frameMs, clip)
                        } catch {
                            failed = true
                        }
                        isRendering = false
                    }
                } label: {
                    Text(isRendering ? "正在抽帧…" : "使用这段片段")
                        .fontWeight(.semibold)
                        .frame(maxWidth: 260, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(Moto.ink)
                .disabled(isRendering)
            } else if failed {
                Text("无法读取这段视频，请换一段。")
                    .font(.footnote)
                    .foregroundStyle(Moto.critical)
            } else {
                ProgressView()
            }

            Text("视频按 4 帧/秒抽帧成 200 × 200 画面，圆屏循环播放这段片段。")
                .font(.caption2)
                .foregroundStyle(Moto.inkTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task {
            let asset = AVURLAsset(url: videoURL)
            if let seconds = try? await asset.load(.duration) {
                duration = seconds.seconds
            }
        }
    }
}

/// AVPlayerLayer-backed looping preview; VideoPlayer cannot loop by itself.
private struct CarouselLoopingVideo: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> CarouselLoopingVideoView {
        CarouselLoopingVideoView(url: url)
    }

    func updateUIView(_ uiView: CarouselLoopingVideoView, context: Context) {}
}

final private class CarouselLoopingVideoView: UIView {
    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private let playerLayer = AVPlayerLayer()

    init(url: URL) {
        super.init(frame: .zero)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.player = player
        layer.addSublayer(playerLayer)
        let item = AVPlayerItem(url: url)
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.isMuted = true
        player.play()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

/// 轮播设置主页：5 个槽位 + 全局转场动画 + 同步。
private struct SlotRef: Identifiable {
    let id: Int
}

struct CarouselSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var editingSlot: SlotRef?
    @State private var previews: [Int: UIImage] = [:]
    @State private var infos: [Int: CarouselSlotInfo] = [:]
    @State private var transition = CarouselStore.transition
    @State private var syncError: String?

    var body: some View {
        List {
            Section {
                Picker("切换动画", selection: $transition) {
                    ForEach(CarouselTransitionOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: transition) { newValue in
                    CarouselStore.transition = newValue
                }
            } header: {
                Text("轮播切换动画")
            } footer: {
                Text("切换槽位时的过渡效果，同步后生效。")
            }

            Section {
                ForEach(0 ..< CarouselStore.count, id: \.self) { slot in
                    Button {
                        editingSlot = SlotRef(id: slot)
                    } label: {
                        row(slot: slot)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            CarouselStore.clear(slot)
                            refresh()
                            model.syncCarouselToDisplay(force: true)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("轮播内容（最多 5 个）")
            } footer: {
                Text("每个槽位可以放一张照片或一段不超过 5 秒的视频；视频在手机上抽帧后发到圆屏播放。圆屏左右滑到「轮播」页即可看到。")
            }

            Section {
                Button {
                    model.syncCarouselToDisplay()
                } label: {
                    HStack {
                        Text("同步到圆屏")
                        Spacer()
                        if model.isSyncingCarousel {
                            ProgressView(value: model.carouselSyncProgress)
                                .frame(width: 90)
                                .tint(Moto.ink)
                        }
                    }
                }
                .disabled(!model.deviceReady || !model.device.supportsCarousel ||
                          model.isSyncingCarousel || infos.values.isEmpty)
                if let syncError {
                    Text(syncError)
                        .font(.footnote)
                        .foregroundStyle(Moto.critical)
                }
            } footer: {
                if !model.device.supportsCarousel {
                    Text("当前固件不支持照片轮播，请先更新固件。")
                } else {
                    Text("连接圆屏后也会自动同步；上传大视频时导航数据优先传输，请耐心等待。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("照片轮播")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingSlot) { ref in
            CarouselAssetPicker(slot: ref.id) {
                refresh()
                model.syncCarouselToDisplay()
            }
        }
        .onAppear { refresh() }
        .onReceive(model.$carouselSyncError) { syncError = $0 }
    }

    @ViewBuilder
    private func row(slot: Int) -> some View {
        HStack(spacing: 14) {
            if let preview = previews[slot] {
                Image(uiImage: preview)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                Image(systemName: "plus.circle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Moto.inkSecondary)
                    .frame(width: 52, height: 52)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(infos[slot] == nil ? "添加照片或视频" : "槽位 \(slot + 1)")
                    .foregroundStyle(Moto.ink)
                if let info = infos[slot] {
                    Text(info.isVideo
                         ? "视频 · \(String(format: "%.1f", Double(info.frameCount) / Double(CarouselStore.videoFPS)))s · \(info.frameCount) 帧"
                         : "照片 · 1 帧")
                        .font(.subheadline)
                        .foregroundStyle(Moto.inkSecondary)
                }
            }
            Spacer()
            if infos[slot] != nil {
                Image(systemName: "arrow.2squarepath")
                    .foregroundStyle(Moto.inkSecondary)
            }
        }
    }

    private func refresh() {
        transition = CarouselStore.transition
        for slot in 0 ..< CarouselStore.count {
            previews[slot] = CarouselStore.preview(slot)
            infos[slot] = CarouselStore.info(slot)
        }
    }
}
