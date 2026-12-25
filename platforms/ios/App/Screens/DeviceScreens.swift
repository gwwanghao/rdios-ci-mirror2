import Foundation
import SwiftUI
import UIKit

/// "My display" as a sheet from home or the ride screen.
struct DeviceSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            DeviceDetailView(model: model)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("device-details-done")
                    }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .background(Moto.canvas.ignoresSafeArea())
    }
}

/// The display's live 3D preview. The projected map is recomputed on a slow
/// cadence instead of on every 25 Hz navigation tick; doing it at tick rate
/// made the home hero and this sheet stutter while the demo was running.
///
/// 169 修复：去掉 GeometryReader + StageFacePreview.equatable 组合。越狱机
/// 上这两个修饰器叠加会让 SwiftUI 在每次蓝牙快照 / 状态变更后多触发一轮
/// UIKit layout，最终把主线程拖进 recursive layout 循环（栈满是
/// UIKitCore + SwiftUI 的 layout 回调）。改成固定 size 的直接渲染。
struct LiveDeviceStage: View {
    @ObservedObject var model: AppModel
    var interactive = true

    /// 是否用 3D 建模（SceneKit + Metal）实时渲染：屏内是实时 RoundFace 贴图，
    /// 带入场回正动画和横向拖动转体。首页开启；设备页的 List 行里保持 2D 画布，
    /// 避免 SceneKit 视图参与 List 的自测量。
    var use3D = false

    @State private var face: RoundFace?

    /// 3D 总开关，默认开启。要临时退回 2D 画布，把 UserDefaults 的
    /// rounddisplay.ThreeDStage 设为 false 后重开 App。
    private static let threeDEnabled: Bool =
        (UserDefaults.standard.object(forKey: "rounddisplay.ThreeDStage") as? Bool) ?? true

    var body: some View {
        ZStack {
            if let face {
                if use3D && Self.threeDEnabled {
                    DeviceStage(face: face, interactive: interactive)
                } else if DiagFlags.isOff("preview") {
                    Circle()
                        .fill(Color.black)
                        .frame(width: 180, height: 180)
                } else {
                    RoundFaceCanvas(face: face)
                        .frame(width: 180, height: 180)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 2))
                }
            }
            if face == nil {
                ProgressView()
                    .tint(Moto.inkSecondary)
                    .accessibilityLabel("正在加载圆屏预览")
            }
        }
        .task {
            face = RoundFace.current(for: model)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled else { break }
                let next = RoundFace.current(for: model)
                MainWatchdog.count(4) // 圆屏预览刷新
                if next != face { face = next }
            }
        }
    }
}

/// 旧的等值包装，保留给 DeviceDetailView List 内使用——那里是静态行，
/// 父视图不会在 Bluetooth 状态变更时重排，所以 Equatable 没副作用。
private struct StageFacePreview: View, Equatable {
    let face: RoundFace

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.face == rhs.face }

    var body: some View {
        RoundFaceCanvas(face: face)
    }
}

/// The display: live model, connection control, and its own settings.
///
/// body 一定不能写成一个大而全的 List：嵌套修饰器会让 SwiftUI 生成几百
/// 字符长的巨型泛型类型，Swift 运行时第一次完成它的类型元数据时会递归
/// 展开并直接 SIGSEGV（dSYM 符号化确认过崩溃帧）。这里把每一段拆成独立
/// 的小 struct，让每个类型都足够小。
struct DeviceDetailView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            DeviceStageSection(model: model)
            DeviceStatusSection(model: model)
            if model.deviceReady {
                DeviceConnectionInfoSection(model: model)
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("我的圆屏")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { MainWatchdog.mark("page device") }
        .accessibilityIdentifier("device-details-sheet")
    }
}

private struct DeviceStageSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            LiveDeviceStage(model: model, use3D: true)
                .frame(height: 210)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }
}

private struct DeviceStatusSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                DeviceStatusHeader(model: model)
                Text(model.deviceName)
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(Moto.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(model.deviceDetailText)
                    .font(.body)
                    .foregroundStyle(Moto.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
                DeviceConnectionButton(model: model)
            }
            .padding(.vertical, 6)
        }
    }
}

private struct DeviceStatusHeader: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            StatusLamp(color: model.deviceStatusColor, isLive: model.deviceIsBusy)
            Text(model.deviceStatusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Moto.inkSecondary)
        }
    }
}

private struct DeviceConnectionButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            switch model.device.connection {
            case .idle, .failed, .bluetoothUnavailable:
                Button(model.connectionActionTitle) {
                    if model.needsBluetoothPermission {
                        openSystemSettings()
                    } else {
                        model.toggleDeviceConnection()
                    }
                }
                .buttonStyle(MotoPrimaryButtonStyle())
            case .connected, .connecting, .scanning:
                Button(model.connectionActionTitle, action: model.toggleDeviceConnection)
                    .buttonStyle(MotoSecondaryButtonStyle())
            }
        }
        .accessibilityIdentifier("device-connection-action")
    }
}

private struct DeviceSettingsSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            DeviceSwipeModePicker(model: model)
            DevicePagesLink(model: model)
        } header: {
            Text("圆屏设置")
        }
    }
}

/// 高德导航投屏：原先放在「首页展示项」里，实际是圆屏行为开关，
/// 统一收到「圆屏设置」，避免用户为了开投屏先进一个改页面顺序的列表。
private struct AmapMirrorSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            Toggle("高德导航投屏", isOn: deferred(Binding(
                get: { model.amapMirrorEnabled },
                set: { model.setAmapMirrorEnabled($0) }
            )))
            .disabled(!model.wifiMirrorEnabled)
            if model.amapMirrorEnabled {
                Text(mirrorStatusText)
                    .font(.subheadline)
                    .foregroundStyle(Moto.inkSecondary)
                TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                    Text(touchDiagText)
                        .font(.caption)
                        .foregroundStyle(Moto.inkSecondary)
                }
                NavSamplingView(sampling: model.navSampling)
            }
        } header: {
            Text("高德导航投屏")
        }
    }

    /// 插件在 SpringBoard 侧的注入回报，用于判断触摸是否真的注入了。
    private var touchDiagText: String {
        var candidates: [URL] = []
        if let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first {
            candidates.append(documents.appendingPathComponent("MotoSBTouchDiag.txt"))
        }
        candidates.append(URL(fileURLWithPath: "/var/mobile/Documents/MotoSBTouchDiag.txt"))
        for url in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "注入诊断：" + text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return "注入诊断：SpringBoard 侧还没有回报"
    }

    /// 插件侧是否还在送数据。没有事件时给排障提示，有事件时给相对时间。
    private var mirrorStatusText: String {
        let touchSuffix = " · 圆屏手势 \(model.mirrorTouchCount) 次"
        if let last = model.mirrorLastEventAt {
            let seconds = max(0, Int(Date().timeIntervalSince(last)))
            if seconds < 5 { return "刚刚收到高德导航数据" + touchSuffix }
            if seconds < 60 { return "\(seconds) 秒前收到高德导航数据" + touchSuffix }
            return "\(seconds / 60) 分钟前收到高德导航数据" + touchSuffix
        }
        if model.mirrorPluginConnected {
            return "插件已连接，等待高德开始导航" + touchSuffix
        }
        // 把「App 侧监听是否正常」带出来，否则用户只能看到一句「插件未连接」，
        // 没法区分是插件没注入高德还是 App 没监听上。
        let listener = model.mirrorListenerReady ? "App 监听正常" : "App 监听未启动"
        return "插件未连接（\(listener)；请确认已安装越狱插件、respring 并重启高德）"
    }
}

/// 画面通道：蓝牙 / Wi-Fi 切换与手机热点凭据。
private struct TransportChannelSection: View {
    @ObservedObject var model: AppModel
    @State private var hotspotSSID =
        UserDefaults.standard.string(forKey: "rounddisplay.HotspotSSID")
        ?? UIDevice.current.name
    @State private var hotspotPassword =
        UserDefaults.standard.string(forKey: "rounddisplay.HotspotPassword") ?? ""

    var body: some View {
        Section {
            // 切换必须先有热点凭据，所以这里只显示当前通道，切换交给下面
            // 的按钮：否则第一次点 Wi-Fi 会因为密码为空静默失败。
            LabeledContent("画面通道", value: model.wifiMirrorEnabled ? "Wi-Fi" : "蓝牙")
            LabeledContent("链路状态", value: model.wifiMirrorStatus)
                .font(.subheadline)
            TextField("手机个人热点名称", text: $hotspotSSID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("热点密码（至少 8 位）", text: $hotspotPassword)
            Button(model.wifiMirrorEnabled ? "切回蓝牙通道" : "切到 Wi-Fi 通道") {
                if model.wifiMirrorEnabled {
                    model.switchTransportToBluetooth()
                } else {
                    model.switchTransportToWiFi(
                        ssid: hotspotSSID, password: hotspotPassword
                    )
                }
            }
            .disabled(!model.wifiMirrorEnabled &&
                      (hotspotSSID.isEmpty || hotspotPassword.count < 8))
            Button("打开个人热点设置") {
                // iPhone 只有停在这个页面才广播热点名，直接带用户跳过去。
                if let url = URL(string: "App-Prefs:root=PersonalHotspot") {
                    UIApplication.shared.open(url)
                }
            }
        } header: {
            Text("画面通道")
        }
    }

}

private struct DeviceSwipeModePicker: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Picker("圆屏翻页手势", selection: deferred(Binding(
            get: { model.pageSwipeMode },
            set: { model.setPageSwipeMode($0) }
        ))) {
            Text("左右滑动").tag(0)
            Text("上下滑动").tag(1)
        }
        .pickerStyle(.segmented)
    }
}

private struct DevicePagesLink: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationLink {
            HomePagesSettingsView(model: model)
        } label: {
            HStack {
                Label("首页设置", systemImage: "square.stack")
                Spacer()
                Text("\(visibleCount) 页")
                    .foregroundStyle(Moto.inkSecondary)
            }
        }
        .accessibilityIdentifier("display-page-settings")
    }

    private var visibleCount: Int {
        model.displayPages.order.filter { !model.displayPages.hidden.contains($0) }.count + 1
    }
}

private struct DeviceConnectionInfoSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("连接信息") {
            LabeledContent("蓝牙协议", value: model.device.negotiatedProtocol)
        }
    }
}

/// 每秒更新的投屏链路采样。独立观察对象避免整个设置页跟着刷新。
struct NavSamplingView: View {
    @ObservedObject var sampling: NavSamplingModel
    @State private var copied = false

    var body: some View {
        DisclosureGroup("投屏实时采样") {
            VStack(alignment: .leading, spacing: 10) {
                Text("BLE 发送")
                    .font(.caption.weight(.semibold))
                Text(sampling.bleLatest)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Moto.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("高德采集与回环发送")
                    .font(.caption.weight(.semibold))
                Text(sampling.producerLatest)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Moto.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(copied ? "已复制最近采样" : "复制最近采样") {
                    UIPasteboard.general.string = sampling.exportText
                    copied = true
                }
                .disabled(!sampling.hasSamples)
                Text("每路保留最近30条。可从高德切回本页面展开查看并复制，无需连接电脑。")
                    .font(.caption2)
                    .foregroundStyle(Moto.inkSecondary)
            }
            .padding(.vertical, 6)
        }
    }
}

/// 174：绑定 setter 是在 SwiftUI 更新事务里同步执行的。List 行里的 Toggle /
/// Picker / Slider / DatePicker 一旦在 setter 里改 `@Published`，SwiftUI 会在
/// 同一次事务里把整棵视图树重新失效重算——真机卡死栈里 AttributeGraph 的递归
/// 就是这个样子（主线程 100%，栈里是重复的 SwiftUI 帧 + CollectionViewCore）。
/// 统一把 setter 推迟到下一个 runloop：控件晚一帧跟上，循环彻底消失。
private func deferred<T>(_ binding: Binding<T>) -> Binding<T> {
    Binding(
        get: { binding.wrappedValue },
        set: { value in DispatchQueue.main.async { binding.wrappedValue = value } }
    )
}

/// 投屏与无线通道设置。
struct ChannelSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            AmapMirrorSection(model: model)
            TransportChannelSection(model: model)
            // 蓝牙结构化导航只走 BLE：Wi-Fi 通道下整条链路都不存在，入口直接隐藏，
            // 避免用户误以为切到 Wi-Fi 后还能收到高德指引。
            if !model.wifiMirrorEnabled {
                Section {
                    Toggle("自动监听高德导航", isOn: deferred(Binding(
                        get: { model.bluetoothAmapNavigationEnabled },
                        set: { model.setBluetoothAmapNavigationEnabled($0) }
                    )))
                    if model.bluetoothAmapNavigationEnabled {
                        Text(model.bluetoothAmapStatusText)
                            .font(.subheadline)
                            .foregroundStyle(Moto.inkSecondary)
                    }
                } header: {
                    Text("蓝牙导航")
                }
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("通道设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 圆屏正常亮度与按时段调暗设置。
struct BrightnessSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("圆屏亮度", value: "\(model.displayBrightness)%")
                    Slider(value: deferred(Binding(
                        get: { Double(model.displayBrightness) },
                        set: { model.setDisplayBrightness(Int($0.rounded())) }
                    )), in: 1...100, step: 1)
                    .tint(Moto.ink)
                    .accessibilityLabel("圆屏亮度")
                    .accessibilityValue("\(model.displayBrightness)%")
                }
            }

            Section {
                Toggle("按时段自动调暗", isOn: deferred(Binding(
                    get: { model.nightDimEnabled },
                    set: { model.setNightDimEnabled($0) }
                )))
                if model.nightDimEnabled {
                    DatePicker(
                        "开始时间",
                        selection: deferred(Binding(
                            get: {
                                Calendar.current.date(
                                    bySettingHour: model.nightStartMinutes / 60,
                                    minute: model.nightStartMinutes % 60,
                                    second: 0, of: Date()
                                ) ?? Date()
                            },
                            set: { date in
                                let parts = Calendar.current.dateComponents(
                                    [.hour, .minute], from: date
                                )
                                model.setNightStartMinutes(
                                    (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                                )
                            }
                        )),
                        displayedComponents: .hourAndMinute
                    )
                    DatePicker(
                        "结束时间",
                        selection: deferred(Binding(
                            get: {
                                Calendar.current.date(
                                    bySettingHour: model.nightEndMinutes / 60,
                                    minute: model.nightEndMinutes % 60,
                                    second: 0, of: Date()
                                ) ?? Date()
                            },
                            set: { date in
                                let parts = Calendar.current.dateComponents(
                                    [.hour, .minute], from: date
                                )
                                model.setNightEndMinutes(
                                    (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                                )
                            }
                        )),
                        displayedComponents: .hourAndMinute
                    )
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("夜间亮度", value: "\(model.nightBrightness)%")
                        Slider(value: deferred(Binding(
                            get: { Double(model.nightBrightness) },
                            set: { model.setNightBrightness(Int($0.rounded())) }
                        )), in: 1...100, step: 1)
                        .tint(Moto.ink)
                        .accessibilityLabel("夜间亮度")
                        .accessibilityValue("\(model.nightBrightness)%")
                    }
                }
            } header: {
                Text("时段调暗")
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("亮度调节")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func timeText(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}

/// 圆屏首页展示项：控制圆屏上有哪些页面、顺序与表情内容。
struct HomePagesSettingsView: View {
    @ObservedObject var model: AppModel
    /// 默认非编辑态，行内入口可直接点击；点右上角「编辑」再拖动排序。
    @State private var editMode: EditMode = .inactive

    var body: some View {
        List {
            Section {
                ForEach(model.displayPages.order.filter {
                    !RoundDisplayPages.retiredPages.contains($0) && !$0.isAppendedPage
                }) { page in
                    Toggle(isOn: visibleBinding(page)) {
                        HStack(spacing: 14) {
                            if page.assetName.isEmpty {
                                MotoRowIcon(systemImage: page.systemImageName)
                            } else {
                                HomeRowIcon(asset: page.assetName)
                            }
                            Text(page.title).foregroundStyle(Moto.ink)
                        }
                    }
                }
                .onMove { source, destination in
                    model.reorderDisplayPages(fromOffsets: source, toOffset: destination)
                }
                // 表情页已在圆屏侧下线，这里不再给入口（RoundDisplayPages.retiredPages）。
                Toggle(isOn: deferred(Binding(
                    get: { model.displaySettingsPageEnabled },
                    set: { model.setDisplaySettingsPageEnabled($0) }
                ))) {
                    HStack(spacing: 14) {
                        MotoRowIcon(systemImage: "gearshape")
                        Text("设置").foregroundStyle(Moto.ink)
                    }
                }
                .disabled(model.deviceReady && !model.device.supportsSettingsPage)
                // 天气页和设置页一样不占首页那 4 个可拖动槽位：圆屏页序的 3bit 槽位
                // 已经排满，固件按 WeatherInfo 里的 page_enabled 把它追加到末尾。
                Toggle(isOn: deferred(Binding(
                    get: { model.weatherPageEnabled },
                    set: { model.setWeatherPageEnabled($0) }
                ))) {
                    HStack(spacing: 14) {
                        MotoRowIcon(systemImage: "cloud.sun")
                        Text("天气").foregroundStyle(Moto.ink)
                        Spacer(minLength: 8)
                        if let weather = model.weatherSnapshot {
                            Text(weather.tempC == RoundWeatherSnapshot.noValue
                                 ? weather.city
                                 : "\(weather.city) \(weather.tempC)°")
                                .font(.subheadline)
                                .foregroundStyle(Moto.inkSecondary)
                        }
                    }
                }
                // 12-25（需求 2）：车辆信息加入「首页展示项」。
                // 它是追加页，不占 3bit 槽位（槽位已被既有页面占满），也不参与
                // 拖动排序——顺序由固件固定（设置页之前）。要调显示哪些字段，
                // 进「车辆信息」详情页勾选。
                //
                // 显隐走 displayPages.hidden，与其它页面同一套机制：这样
                // 「首页展示项」里勾选/取消，和车辆详情页里的判断永远一致，
                // 不会出现两个开关互相打架。
                Toggle(isOn: deferred(Binding(
                    get: { !model.displayPages.hidden.contains(.vehicle) },
                    set: { model.setDisplayPage(.vehicle, visible: $0) }
                ))) {
                    HStack(spacing: 14) {
                        MotoRowIcon(systemImage: "car")
                        Text("车辆信息").foregroundStyle(Moto.ink)
                        Spacer(minLength: 8)
                        Text(model.displayPages.hidden.contains(.vehicle)
                             ? "已隐藏"
                             : model.vehicleRoundSummary)
                            .font(.subheadline)
                            .foregroundStyle(Moto.inkSecondary)
                    }
                }
            } header: {
                Text("首页展示项")
            }

            if !model.deviceReady {
                Section { Text("连接圆屏后自动同步。").foregroundStyle(Moto.inkSecondary) }
            } else if !model.device.supportsDisplayPageOrder {
                Section { Text("请更新圆屏固件以同步页面设置。").foregroundStyle(Moto.inkSecondary) }
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("首页设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .environment(\.editMode, $editMode)
    }

    private func visibleBinding(_ page: RoundDisplayPage) -> Binding<Bool> {
        deferred(Binding(
            get: { !model.displayPages.hidden.contains(page) },
            set: { model.setDisplayPage(page, visible: $0) }
        ))
    }

}

/// 圆屏车速页的门槛与配色。
struct SpeedSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("显示车速门槛",
                                   value: "\(model.speedShowThreshold) km/h")
                    Slider(value: deferred(Binding(
                        get: { Double(model.speedShowThreshold) },
                        set: { model.setSpeedShowThreshold(Int($0.rounded())) }
                    )), in: 5...60, step: 5)
                    .tint(Moto.ink)
                    .accessibilityLabel("显示车速门槛")
                }
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("变色门槛",
                                   value: "\(model.speedColorThreshold) km/h")
                    Slider(value: deferred(Binding(
                        get: { Double(model.speedColorThreshold) },
                        set: { model.setSpeedColorThreshold(Int($0.rounded())) }
                    )), in: 15...160, step: 5)
                    .tint(Moto.ink)
                    .accessibilityLabel("变色门槛")
                }
                ColorPicker("车速颜色", selection: deferred(Binding(
                    get: { Color(hexRGB: model.speedColorHex) },
                    set: { model.setSpeedColorHex($0.rgbHex ?? 0xC2453C) }
                )), supportsOpacity: false)
            } header: {
                Text("车速页显示")
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("车速设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 车速页时间设置（12-20 起为系统级：对所有主题生效，不属于任何单个主题）。
struct TimeSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            Section {
                Picker("时间格式", selection: Binding(
                    get: { model.timeSettings.format },
                    set: {
                        model.updateTimeSettings(format: $0,
                                                 size: model.timeSettings.size,
                                                 color: model.timeSettings.color)
                    }
                )) {
                    Text("24 小时制").tag(0)
                    Text("12 小时制").tag(1)
                }
                .pickerStyle(.segmented)
                Stepper(value: Binding(
                    get: { model.timeSettings.size == 0 ? 100 : model.timeSettings.size },
                    set: {
                        model.updateTimeSettings(format: model.timeSettings.format,
                                                 size: $0 == 100 ? 0 : $0,
                                                 color: model.timeSettings.color)
                    }
                ), in: 50 ... 200, step: 10) {
                    Text("时间字号 \(model.timeSettings.size == 0 ? "默认" : "\(model.timeSettings.size)%")")
                }
                ColorPicker("时间颜色", selection: Binding(
                    get: { Color(hexRGB: model.timeSettings.color == 0 ? 0xF2F5F8 : model.timeSettings.color) },
                    set: {
                        model.updateTimeSettings(format: model.timeSettings.format,
                                                 size: model.timeSettings.size,
                                                 color: $0.rgbHex ?? 0)
                    }
                ), supportsOpacity: false)
            } header: {
                Text("车速页时间")
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("车速页时间")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 圆屏开机画面选择。
struct BootLogoView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            Section {
                Picker("开机画面", selection: deferred(Binding(
                    get: { model.displayBootLogo },
                    set: { model.setDisplayBootLogo($0) }
                ))) {
                    Text("roundDisplay 品牌").tag(0)
                    Text("Citroën 字标").tag(1)
                    Text("雪铁龙车标").tag(2)
                    Text("C5X 车模").tag(4)
                    Text("镂空车模").tag(5)
                }
                .pickerStyle(.menu)
            } header: {
                Text("圆屏开机画面")
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("开机画面")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 联动设置：消息提醒与消息弹窗停留（12-25 需求 5：音乐相关移到「音乐设置」）。
struct LinkageSettingsView: View {
    @ObservedObject var model: AppModel
    @AppStorage("rounddisplay.MessageNotificationsEnabled")
    private var messageNotificationsEnabled = true

    var body: some View {
        List {
            Section {
                Toggle("消息提醒", isOn: $messageNotificationsEnabled)
            } header: {
                Text("消息提醒")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("消息弹窗停留",
                                   value: "\(model.noticeHoldSeconds) 秒")
                    Slider(value: deferred(Binding(
                        get: { Double(model.noticeHoldSeconds) },
                        set: { model.setNoticeHoldSeconds(Int($0.rounded())) }
                    )), in: 2...20, step: 1)
                    .tint(Moto.ink)
                    .accessibilityLabel("消息弹窗停留时长")
                }
            } header: {
                Text("消息弹窗")
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("联动设置")
        .navigationBarTitleDisplayMode(.inline)
    }

}

/// 12-25（需求 5）：音乐相关的设置原先散在「联动设置」（播放器开关）与「首页
/// 设置」（歌词样式）两处，找一个要翻两个页面。现在集中成独立的一页。
struct MusicSettingsView: View {
    @ObservedObject var model: AppModel
    @AppStorage("rounddisplay.MusicPlayersEnabled")
    private var musicPlayersEnabled = true

    var body: some View {
        List {
            Section {
                Toggle("读取系统播放器", isOn: $musicPlayersEnabled)
                    .font(.subheadline)
                Toggle(isOn: deferred(Binding(
                    get: { !model.displayPages.hidden.contains(.music) },
                    set: { model.setDisplayPage(.music, visible: $0) }
                ))) {
                    HStack(spacing: 14) {
                        MotoRowIcon(systemImage: "music.note")
                        Text("圆屏音乐页").foregroundStyle(Moto.ink)
                    }
                }
            } header: {
                Text("音乐")
            }

            Section {
                NavigationLink {
                    LyricStyleSettingsView(model: model)
                } label: {
                    HStack(spacing: 14) {
                        MotoRowIcon(systemImage: "text.quote")
                        Text("歌词样式").foregroundStyle(Moto.ink)
                        Spacer(minLength: 8)
                        Text(model.lyricStyle.summaryText)
                            .font(.subheadline)
                            .foregroundStyle(Moto.inkSecondary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("音乐设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 9 种 NOMI 表情的轮播勾选。勾选顺序固定为固件设计顺序，取消勾选后
/// 圆屏会从轮播里跳过该表情。
private struct FaceExpressionsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            Section {
                ForEach(Array(AppModel.faceExpressionNames.enumerated()), id: \.offset) { index, name in
                    Toggle(isOn: deferred(Binding(
                        get: { model.faceExpressionMask & (1 << index) != 0 },
                        set: { model.setFaceExpression(index, enabled: $0) }
                    ))) {
                        HStack(spacing: 12) {
                            Text(String(format: "%02d", index + 1))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(Moto.inkSecondary)
                                .frame(width: 22, alignment: .leading)
                            Text(name).foregroundStyle(Moto.ink)
                        }
                    }
                }
            } header: {
                Text("参与轮播的表情")
            }
        }
        .listStyle(.insetGrouped)
        .motoCanvas()
        .navigationTitle("表情内容")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension RoundDisplayPage {
    /// Leading mark asset for the 首页展示项 list (black template image).
    var assetName: String {
        switch self {
        case .navigation: return "HomeIconNav"
        case .speed: return "HomeIconSpeed"
        case .music: return "HomeIconMusic"
        case .carousel: return ""
        case .face: return ""
        case .vehicle: return ""
        }
    }

    /// 没有对应位图资源时改用的 SF Symbol（照片轮播 / 表情 / 车辆信息）。
    var systemImageName: String {
        switch self {
        case .navigation: return "location.north.circle"
        case .speed: return "speedometer"
        case .music: return "music.note"
        case .carousel: return "photo.stack"
        case .face: return "face.smiling"
        case .vehicle: return "car"
        }
    }
}

private struct HomeRowIcon: View {
    let asset: String

    var body: some View {
        Image(asset)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 17, height: 17)
            .foregroundStyle(Color.black)
            .frame(width: 32, height: 32)
            .background(Moto.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }
}

func settingsLabel(_ title: String, systemImage: String, value: String? = nil) -> some View {
    HStack(spacing: 14) {
        MotoRowIcon(systemImage: systemImage)
        Text(title).foregroundStyle(Moto.ink)
        Spacer(minLength: 8)
        if let value {
            Text(value)
                .foregroundStyle(Moto.inkSecondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Round-display previews

/// 主题缩略预览：直接复用完整圆屏画布再缩放，和圆屏上看到的画面完全一致。
struct ClassicFacePreview: View {
    let theme: FaceTheme
    /// 缩略边长；主题选择卡里用 76pt 小图，其他位置保持 100pt。
    var side: CGFloat = 100

    private var face: RoundFace {
        var ride = RoundFace.Ride(
            status: .navigating,
            maneuverSymbol: "arrow.turn.up.right",
            distanceValue: "300",
            distanceUnit: "m",
            progressPermille: 886,
            route: [],
            traffic: "preview"
        )
        ride.speedLimitKPH = 60
        ride.speedKPH = 45
        ride.lanes = [1, 3, 3, 3, 5]
        ride.laneLit = [false, true, true, true, false]
        ride.zoneActive = true
        ride.zoneAverageKPH = 58
        ride.zoneLimitKPH = 60
        ride.zoneProgressPermille = 620
        ride.demoState = 3
        return RoundFace(content: .ride(ride), theme: theme)
    }

    var body: some View {
        RoundFaceCanvas(face: face)
            .frame(width: 466, height: 466)
            .scaleEffect(side / 466.0)
            .frame(width: side, height: side)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Moto.hairline, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// A miniature of the 车速 page for the selected theme.
private struct SpeedFacePreview: View {
    let theme: FaceTheme

    var body: some View {
        SpeedFaceView(theme: theme, speedKPH: 45)
            .scaleEffect(100.0 / 466.0)
            .frame(width: 100, height: 100)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Moto.hairline, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

/// A miniature of the roundDisplay's boot screen.
private struct BootLogoPreview: View {
    let logo: Int

    var body: some View {
        ZStack {
            Circle().fill(Color.black)
            if logo == 0 {
                Text("roundDisplay")
                    .font(.system(size: 18, weight: .heavy))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                    .foregroundColor(.white)
            } else if logo == 1 {
                Text("CITROEN")
                    .font(.system(size: 18, weight: .heavy))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                    .foregroundColor(.white)
            } else if logo == 2 {
                Image("CitroenMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 48, height: 43)
            } else {
                Image("C5XCar")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 142, height: 70)
            }
        }
        .frame(width: 200, height: 200)
        .scaleEffect(100.0 / 200.0)
        .frame(width: 100, height: 100)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Moto.hairline, lineWidth: 1))
        .animation(.easeInOut(duration: 0.25), value: logo)
        .accessibilityHidden(true)
    }
}


extension Color {
    init(hexRGB: Int) {
        self.init(
            red: Double((hexRGB >> 16) & 0xFF) / 255.0,
            green: Double((hexRGB >> 8) & 0xFF) / 255.0,
            blue: Double(hexRGB & 0xFF) / 255.0
        )
    }

    /// Converted through UIColor so wide-gamut display values round-trip to sRGB 8-bit.
    var rgbHex: Int? {
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard ui.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return (Int((r * 255).rounded()) << 16)
            | (Int((g * 255).rounded()) << 8)
            | Int((b * 255).rounded())
    }
}
