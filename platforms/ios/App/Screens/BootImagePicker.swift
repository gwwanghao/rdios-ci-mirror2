import AVFoundation
import AVKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum BootSlotKind: String {
    case image
    case video
}

/// Two saved custom boot designs. The display still receives one 466 x 466
/// RGB565 still image; videos are previewed here and written as a single frame
/// because the round display has no video decoder.
enum BootSlotStore {
    static let count = 2

    private static var root: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else {
            return nil
        }
        let url = base.appendingPathComponent("BootSlots", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func directory(_ slot: Int) -> URL? {
        guard let root, slot >= 0, slot < count else { return nil }
        let url = root.appendingPathComponent("slot\(slot)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func kind(_ slot: Int) -> BootSlotKind? {
        guard let directory = directory(slot) else { return nil }
        let value = try? String(contentsOf: directory.appendingPathComponent("kind.txt"),
                                encoding: .utf8)
        return value.flatMap(BootSlotKind.init(rawValue:))
    }

    static func preview(_ slot: Int) -> UIImage? {
        guard let directory = directory(slot) else { return nil }
        return UIImage(contentsOfFile: directory.appendingPathComponent("preview.jpg").path)
    }

    static func rgbData(_ slot: Int) -> Data? {
        guard let directory = directory(slot) else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent("boot.rgb565"))
    }

    static func videoURL(_ slot: Int) -> URL? {
        guard let directory = directory(slot), kind(slot) == .video else { return nil }
        let url = directory.appendingPathComponent("preview.mov")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func saveImage(slot: Int, rgb: Data, preview: UIImage) {
        save(slot: slot, kind: .image, rgb: rgb, preview: preview, video: nil)
    }

    static func saveVideo(slot: Int, rgb: Data, preview: UIImage, video: Data?) {
        save(slot: slot, kind: .video, rgb: rgb, preview: preview, video: video)
    }

    private static func save(slot: Int, kind: BootSlotKind, rgb: Data,
                             preview: UIImage, video: Data?) {
        guard let directory = directory(slot) else { return }
        try? rgb.write(to: directory.appendingPathComponent("boot.rgb565"), options: .atomic)
        if let jpeg = preview.jpegData(compressionQuality: 0.9) {
            try? jpeg.write(to: directory.appendingPathComponent("preview.jpg"), options: .atomic)
        }
        try? kind.rawValue.write(to: directory.appendingPathComponent("kind.txt"),
                                 atomically: true, encoding: .utf8)
        let movie = directory.appendingPathComponent("preview.mov")
        if let video {
            try? video.write(to: movie, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: movie)
        }
    }
}

/// Photo or video picker with a circular preview before writing the display.
struct BootImagePicker: View {
    let slot: Int
    let onConfirm: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var item: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var videoURL: URL?
    @State private var videoFrame: UIImage?
    @State private var videoData: Data?
    @State private var loadFailed = false
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("正在读取…")
                } else if let videoURL, let videoFrame {
                    BootVideoCropView(videoURL: videoURL, frame: videoFrame) { data, preview in
                        BootSlotStore.saveVideo(slot: slot, rgb: data, preview: preview,
                                                video: videoData)
                        onConfirm(data)
                        dismiss()
                    }
                } else if let image {
                    BootCropView(image: image) { data, preview in
                        BootSlotStore.saveImage(slot: slot, rgb: data, preview: preview)
                        onConfirm(data)
                        dismiss()
                    }
                } else {
                    VStack(spacing: 18) {
                        Image(systemName: "photo.circle")
                            .font(.system(size: 56, weight: .light))
                            .foregroundStyle(Moto.inkSecondary)
                        Text("选择图片或视频，按圆屏比例预览后写入")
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
                            Text("无法读取这个文件，请换一张图片或视频。")
                                .font(.footnote)
                                .foregroundStyle(Moto.critical)
                        }
                        Text("视频会在 App 内循环预览；圆屏固件只能显示静态画面，写入的是视频中段的一帧。")
                            .font(.caption2)
                            .foregroundStyle(Moto.inkTertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                }
            }
            .navigationTitle("自定义画面 \(slot + 1)")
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
                    await loadVideo(data)
                } else if let loaded = UIImage(data: data) {
                    image = loaded
                } else {
                    loadFailed = true
                }
            }
        }
    }

    private func loadVideo(_ data: Data) async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        do {
            try data.write(to: url, options: .atomic)
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 932, height: 932)
            let seconds = min(0.8, max(0.1, duration.seconds / 2))
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            let cgImage = try generator.copyCGImage(at: time, actualTime: nil)
            videoFrame = UIImage(cgImage: cgImage)
            videoURL = url
            videoData = data
        } catch {
            loadFailed = true
        }
    }
}

private struct BootVideoCropView: View {
    let videoURL: URL
    let frame: UIImage
    let onConfirm: (Data, UIImage) -> Void
    @State private var isRendering = false

    var body: some View {
        VStack(spacing: 16) {
            Text("视频循环预览 · 圆圈内为圆屏可见区域")
                .font(.footnote)
                .foregroundStyle(Moto.inkSecondary)

            LoopingVideo(url: videoURL)
                .frame(width: 280, height: 280)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 2))

            Button {
                guard !isRendering else { return }
                isRendering = true
                if let result = BootCropView.render(image: frame, side: 466,
                                                    scale: 1, offset: .zero) {
                    onConfirm(result.data, result.preview)
                }
                isRendering = false
            } label: {
                Text("使用这一帧画面")
                    .fontWeight(.semibold)
                    .frame(maxWidth: 260, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(Moto.ink)
            .disabled(isRendering)

            Text("固件不支持视频解码：圆屏开机将显示上面视频的第 \(String(format: "%.1f", 0.8)) 秒画面。")
                .font(.caption2)
                .foregroundStyle(Moto.inkTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// AVPlayerLayer-backed looping preview; VideoPlayer cannot loop by itself.
private struct LoopingVideo: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> LoopingVideoView {
        LoopingVideoView(url: url)
    }

    func updateUIView(_ uiView: LoopingVideoView, context: Context) {}
}

final class LoopingVideoView: UIView {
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

private struct BootCropView: View {
    let image: UIImage
    let onConfirm: (Data, UIImage) -> Void

    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var isRendering = false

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
                .gesture(dragGesture(side: side))
                .simultaneousGesture(magnifyGesture(side: side))

                Button {
                    guard !isRendering else { return }
                    isRendering = true
                    if let result = BootCropView.render(image: image, side: side,
                                                        scale: scale, offset: offset) {
                        onConfirm(result.data, result.preview)
                    }
                    isRendering = false
                } label: {
                    Text("使用这张图片")
                        .fontWeight(.semibold)
                        .frame(maxWidth: 260, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(Moto.ink)
                .disabled(isRendering)

                Text("图片会按 466 × 466 保存为圆屏开机画面，约 \(ByteCountFormatter.string(fromByteCount: Int64(466 * 466 * 2), countStyle: .file))。")
                    .font(.caption2)
                    .foregroundStyle(Moto.inkTertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 12)
        }
    }

    private func dragGesture(side: CGFloat) -> some Gesture {
        DragGesture()
            .onChanged { value in
                let proposed = CGSize(width: baseOffset.width + value.translation.width,
                                      height: baseOffset.height + value.translation.height)
                offset = clamped(proposed, side: side)
            }
            .onEnded { _ in
                baseOffset = offset
            }
    }

    private func magnifyGesture(side: CGFloat) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(4, max(1, baseScale * value))
                offset = clamped(offset, side: side)
            }
            .onEnded { _ in
                baseScale = scale
                offset = clamped(offset, side: side)
                baseOffset = offset
            }
    }

    /// Keeps the photo covering the circular viewport at every zoom level.
    private func clamped(_ proposed: CGSize, side: CGFloat) -> CGSize {
        guard side > 0, image.size.width > 0, image.size.height > 0 else { return proposed }
        let aspect = image.size.width / image.size.height
        let baseWidth = aspect >= 1 ? side * aspect : side
        let baseHeight = aspect >= 1 ? side : side / aspect
        let width = baseWidth * scale
        let height = baseHeight * scale
        let limitX = max(0, (width - side) / 2)
        let limitY = max(0, (height - side) / 2)
        return CGSize(width: min(limitX, max(-limitX, proposed.width)),
                      height: min(limitY, max(-limitY, proposed.height)))
    }

    /// Draws the visible circle into 466 x 466 little-endian RGB565.
    static func render(image: UIImage, side: CGFloat, scale: CGFloat,
                       offset: CGSize) -> (data: Data, preview: UIImage)? {
        let dimension = 466
        let output = CGFloat(dimension)
        guard side > 0, image.size.width > 0, image.size.height > 0 else { return nil }
        let ratio = output / side

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: output, height: output),
                                               format: format)
        let rendered = renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: output, height: output))
            let fill = max(output / image.size.width, output / image.size.height)
            let drawScale = fill * scale
            let width = image.size.width * drawScale
            let height = image.size.height * drawScale
            var x = output / 2 + offset.width * ratio - width / 2
            var y = output / 2 + offset.height * ratio - height / 2
            if width >= output { x = min(0, max(output - width, x)) }
            if height >= output { y = min(0, max(output - height, y)) }
            image.draw(in: CGRect(x: x, y: y, width: width, height: height))
        }
        guard let cgImage = rendered.cgImage else { return nil }

        var pixels = [UInt8](repeating: 0, count: dimension * dimension * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var outputData: Data?
        pixels.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base,
                                          width: dimension,
                                          height: dimension,
                                          bitsPerComponent: 8,
                                          bytesPerRow: dimension * 4,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: output, height: output))

            var data = Data(count: dimension * dimension * 2)
            data.withUnsafeMutableBytes { outputBuffer in
                guard let destination = outputBuffer.bindMemory(to: UInt16.self).baseAddress else { return }
                let source = base.bindMemory(to: UInt8.self, capacity: dimension * dimension * 4)
                for index in 0 ..< (dimension * dimension) {
                    let r = UInt16(source[index * 4]) >> 3
                    let g = UInt16(source[index * 4 + 1]) >> 2
                    let b = UInt16(source[index * 4 + 2]) >> 3
                    destination[index] = (r << 11) | (g << 5) | b
                }
            }
            outputData = data
        }
        guard let data = outputData else { return nil }
        return (data, rendered)
    }
}
