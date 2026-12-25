import SwiftUI
import UIKit

/// 圆屏音乐页悬浮歌词的样式（协议 0x27 LyricStyle）。字段与固件侧
/// `moto::ble::LyricStyle` 一一对应；数值在手机侧先钳一次、编码时再钳一次，
/// 滑杆怎么拖都不会编出一条被固件丢掉的消息。
struct MotoLyricStyle: Codable, Equatable {
    /// 字号档位：0 = 24px / 1 = 28px / 2 = 48px。圆屏用的是烘焙好的位图字体，
    /// 只能在这几档里选，连续缩放会把字边缘抹糊。
    var size = 2
    /// 当前句颜色（0xRRGGBB），默认和固件一致的黄。
    var currentRGB = 0xFFC24A
    /// 下一句颜色，默认青。
    var nextRGB = 0x6EB0C8
    var currentOpa = 100
    var nextOpa = 72
    /// 整块歌词绕圆心的倾斜角度，0..12。
    var tiltDeg = 10
    /// 当前句块与下一句的间距（像素），0..28。
    var gapPx = 12
    var showNext = true

    static let sizeMax = 2
    static let tiltMax = 12
    static let gapMax = 28
    static let opaMin = 10
    static let opaMax = 100
    static let sizeTitles = ["小", "中", "大"]

    var clamped: MotoLyricStyle {
        var copy = self
        copy.size = min(Self.sizeMax, max(0, copy.size))
        copy.currentRGB &= 0xFFFFFF
        copy.nextRGB &= 0xFFFFFF
        copy.currentOpa = min(Self.opaMax, max(Self.opaMin, copy.currentOpa))
        copy.nextOpa = min(Self.opaMax, max(Self.opaMin, copy.nextOpa))
        copy.tiltDeg = min(Self.tiltMax, max(0, copy.tiltDeg))
        copy.gapPx = min(Self.gapMax, max(0, copy.gapPx))
        return copy
    }

    /// 预览用的字号（pt）：按 466 圆屏等比缩到手机上的预览盘。
    var previewPointSize: CGFloat {
        [13.0, 16.0, 27.0][min(Self.sizeMax, max(0, size))]
    }

    var summaryText: String {
        let next = showNext ? " · 带下一句" : ""
        return "\(Self.sizeTitles[min(Self.sizeMax, max(0, size))]) · \(tiltDeg)°\(next)"
    }

    static func color(_ rgb: Int) -> Color {
        Color(.sRGB,
              red: Double((rgb >> 16) & 0xFF) / 255.0,
              green: Double((rgb >> 8) & 0xFF) / 255.0,
              blue: Double(rgb & 0xFF) / 255.0,
              opacity: 1.0)
    }

    static func rgb(_ color: Color) -> Int {
        let ui = UIColor(color)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard ui.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return 0xFFFFFF
        }
        return (Int((red * 255).rounded()) << 16)
            | (Int((green * 255).rounded()) << 8)
            | Int((blue * 255).rounded())
    }
}

/// 歌词样式落盘：整份存一个 JSON，和页面顺序那份一个路子。
enum LyricStyleStore {
    static let defaults = UserDefaults.standard
    private static let key = "rounddisplay.LyricStyle.v1"

    static var style: MotoLyricStyle {
        get {
            guard let data = defaults.data(forKey: key),
                  let saved = try? JSONDecoder().decode(MotoLyricStyle.self, from: data)
            else { return MotoLyricStyle() }
            return saved.clamped
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue.clamped) else { return }
            defaults.set(data, forKey: key)
        }
    }
}

/// 音乐页歌词样式设置：字号、两行各自的颜色与透明度、倾斜度、行距。
/// 改完立即下发（拖动过程中合并成一次写），断开连接时靠 pending 在下次连上补发。
struct LyricStyleSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var style = LyricStyleStore.style
    @State private var pushTask: Task<Void, Never>?

    var body: some View {
        List {
            Section {
                preview
            } footer: {
                Text("预览按圆屏的比例画的：上边是当前句，下边是下一句。圆屏上歌词跟着播放进度滚动，颜色、字号、倾斜和间距都以这里的设置为准。")
            }

            Section {
                Picker("字号", selection: binding(\.size)) {
                    ForEach(0 ... MotoLyricStyle.sizeMax, id: \.self) { tier in
                        Text(MotoLyricStyle.sizeTitles[tier]).tag(tier)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("显示下一句", isOn: binding(\.showNext))
            } header: {
                Text("字号与排布")
            } footer: {
                Text("圆屏的字形是预先烘进固件的位图字体，只能在这三档里切换；下一句会自动比当前句小一档。")
            }

            Section {
                ColorPicker("当前句颜色", selection: colorBinding(\.currentRGB), supportsOpacity: false)
                Slider(value: doubleBinding(\.currentOpa), in: Double(MotoLyricStyle.opaMin)...Double(MotoLyricStyle.opaMax), step: 1) {
                    Text("当前句透明度")
                } minimumValueLabel: {
                    Image(systemName: "circle.fill").opacity(0.25)
                } maximumValueLabel: {
                    Image(systemName: "circle.fill").opacity(1.0)
                }
                Text("当前句透明度 \(style.currentOpa)%")
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)
            } header: {
                Text("当前句")
            }

            Section {
                ColorPicker("下一句颜色", selection: colorBinding(\.nextRGB), supportsOpacity: false)
                    .disabled(!style.showNext)
                Slider(value: doubleBinding(\.nextOpa), in: Double(MotoLyricStyle.opaMin)...Double(MotoLyricStyle.opaMax), step: 1) {
                    Text("下一句透明度")
                } minimumValueLabel: {
                    Image(systemName: "circle.fill").opacity(0.25)
                } maximumValueLabel: {
                    Image(systemName: "circle.fill").opacity(1.0)
                }
                .disabled(!style.showNext)
                Text("下一句透明度 \(style.nextOpa)%")
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)
                Slider(value: doubleBinding(\.gapPx), in: 0...Double(MotoLyricStyle.gapMax), step: 1) {
                    Text("行间距")
                } minimumValueLabel: {
                    Text("紧")
                } maximumValueLabel: {
                    Text("松")
                }
                .disabled(!style.showNext)
                Text("行间距 \(style.gapPx)")
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)
            } header: {
                Text("下一句")
            } footer: {
                Text("透明度低于 10% 在圆屏上就只剩一层影子了，所以最低给到 10%。")
            }

            Section {
                Slider(value: doubleBinding(\.tiltDeg), in: 0...Double(MotoLyricStyle.tiltMax), step: 1) {
                    Text("倾斜度")
                } minimumValueLabel: {
                    Text("平")
                } maximumValueLabel: {
                    Text("斜")
                }
                Text("倾斜度 \(style.tiltDeg)°")
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)
            } header: {
                Text("悬浮倾斜")
            } footer: {
                Text("整块歌词绕圆心转一点角度，做出悬浮感。超过 12° 外侧的字会压到进度环上，所以上限是 12°。")
            }

            Section {
                Button("恢复默认") {
                    apply(MotoLyricStyle())
                }
            } footer: {
                if !model.deviceReady {
                    Text("未连接圆屏：连上后会把这份设置自动补发一次。")
                } else {
                    Text("修改后立即同步到圆屏；旧固件收到会直接丢掉这条，不会有任何影响。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("歌词样式")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { pushTask?.cancel() }
    }

    /// 预览盘：黑底圆 + 两行字，字号/颜色/透明度/倾斜/间距全跟着设置走。
    private var preview: some View {
        ZStack {
            Circle()
                .fill(Moto.ink.opacity(0.06))
            VStack(spacing: CGFloat(max(2, style.gapPx)) * 0.5) {
                Text("我在Twinkle Twinkle里等你")
                    .font(.system(size: style.previewPointSize, weight: .semibold))
                    .foregroundStyle(MotoLyricStyle.color(style.currentRGB)
                        .opacity(Double(style.currentOpa) / 100.0))
                    .lineLimit(1)
                if style.showNext {
                    Text("下一句歌词会小一档、淡一点")
                        .font(.system(size: style.previewPointSize * 0.8, weight: .medium))
                        .foregroundStyle(MotoLyricStyle.color(style.nextRGB)
                            .opacity(Double(style.nextOpa) / 100.0))
                        .lineLimit(1)
                }
            }
            .rotationEffect(.degrees(Double(style.tiltDeg)))
        }
        .frame(height: 200)
        .frame(maxWidth: .infinity)
    }

    private func binding(_ keyPath: WritableKeyPath<MotoLyricStyle, Int>) -> Binding<Int> {
        Binding(
            get: { style[keyPath: keyPath] },
            set: { apply(adjusted(keyPath, $0)) }
        )
    }

    private func binding(_ keyPath: WritableKeyPath<MotoLyricStyle, Bool>) -> Binding<Bool> {
        Binding(
            get: { style[keyPath: keyPath] },
            set: {
                var next = style
                next[keyPath: keyPath] = $0
                apply(next)
            }
        )
    }

    /// 滑杆要的是 Double 绑定，样式里存的是整数档位，这里做一次取整换算。
    private func doubleBinding(_ keyPath: WritableKeyPath<MotoLyricStyle, Int>) -> Binding<Double> {
        Binding(
            get: { Double(style[keyPath: keyPath]) },
            set: { apply(adjusted(keyPath, Int($0.rounded()))) }
        )
    }

    private func colorBinding(_ keyPath: WritableKeyPath<MotoLyricStyle, Int>) -> Binding<Color> {
        Binding(
            get: { MotoLyricStyle.color(style[keyPath: keyPath]) },
            set: {
                var next = style
                next[keyPath: keyPath] = MotoLyricStyle.rgb($0)
                apply(next)
            }
        )
    }

    private func adjusted(_ keyPath: WritableKeyPath<MotoLyricStyle, Int>, _ value: Int) -> MotoLyricStyle {
        var next = style
        next[keyPath: keyPath] = value
        return next
    }

    /// 取色器和滑杆一次拖动会吐出几十次回调，这里合并成 200ms 一次下发，
    /// 不然蓝牙写队列会被同一份样式刷屏。
    private func apply(_ next: MotoLyricStyle) {
        let clamped = next.clamped
        guard clamped != style else { return }
        style = clamped
        pushTask?.cancel()
        pushTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            model.setLyricStyle(clamped)
        }
    }
}
