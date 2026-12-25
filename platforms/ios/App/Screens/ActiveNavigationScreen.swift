import MotoNavigationCore
import SwiftUI
import UIKit

/// The ride: a live mirror of the handlebar display, the three numbers that
/// matter, and the health of every link. The phone can go in a pocket.
struct ActiveNavigationScreen: View {
    @ObservedObject var model: AppModel
    let present: (MotoSheet) -> Void
    /// 返回首页但不结束导航：会话继续在后台运行，首页底部保留浮窗卡片。
    let minimize: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    /// Mirrors the round display's double-tap: close follow or route overview.
    @State private var mapOverview = false

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                header
                if model.needsBackgroundLocation { backgroundLocationHint }
                mirror
                if model.isDemoActive {
                    demoSpeedPanel
                    demoThemePanel
                    demoZonePanel
                }
                metrics
                statusGrid
                if model.isDemoActive {
                    Label("演示中的位置与行驶过程为模拟数据 · 道路 © OpenStreetMap contributors", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(Moto.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, Moto.gutter)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(Moto.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { endBar }
        .navigationTitle(model.isDemoActive ? "演示导航" : "导航中")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button(action: minimize) {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                        Text("返回")
                    }
                }
                .accessibilityLabel("返回，导航继续在后台运行")
                .accessibilityIdentifier("ride-back-button")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { present(.maps) } label: {
                    Image(systemName: "map")
                }
                .accessibilityLabel("离线地图")
                .accessibilityIdentifier("ride-maps-button")
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                StatusLamp(color: model.rideStatusColor, isLive: model.rideIsLive)
                Text(model.rideTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Moto.ink)
            }
            Text(model.activeDestinationName)
                .font(.title2.weight(.bold))
                .foregroundStyle(Moto.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.rideDetail)
                .font(.subheadline)
                .foregroundStyle(model.navigationFailure == nil ? Moto.inkSecondary : Moto.caution)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    /// Locking the phone suspends location unless the rider granted “Always”.
    private var backgroundLocationHint: some View {
        Button {
            model.requestBackgroundLocation()
            if let url = URL(string: UIApplication.openSettingsURLString) {
                openURL(url)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "location.slash.fill")
                    .foregroundStyle(Moto.caution)
                VStack(alignment: .leading, spacing: 3) {
                    Text("锁屏导航需要“始终”定位")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Moto.ink)
                    Text("当前为“使用期间”，锁屏后 roundDisplay 会停止更新。点此修改。")
                        .font(.caption)
                        .foregroundStyle(Moto.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Moto.inkTertiary)
            }
            .padding(14)
            .motoCard()
        }
        .buttonStyle(MotoPressableStyle())
        .accessibilityIdentifier("background-location-hint")
    }

    // MARK: Mirror of the round display

    private var mirror: some View {
        let side: CGFloat = dynamicTypeSize.isAccessibilitySize ? 200 : 270
        let style = model.themeStyleOptions[model.displayTheme]
        return RoundFaceView(face: RoundFace.current(for: model, overview: mapOverview),
                             buildingsVisible: (style?.buildingsMode ?? 0) != 2,
                             mapMinimal: style?.mapMinimal ?? false)
            .frame(width: side, height: side)
            .overlay(Circle().strokeBorder(Moto.hairline, lineWidth: 1))
            .padding(.vertical, 6)
            .contentShape(Circle())
            .onTapGesture(count: 2) { mapOverview.toggle() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("圆屏画面")
            .accessibilityValue(mirrorAccessibilityValue)
            .accessibilityHint("双击切换近景与全览")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: Text(mapOverview ? "切换到近景" : "切换到全览")) {
                mapOverview.toggle()
            }
    }

    /// Lets the rider change the demo cruise speed while it runs; the
    /// simulated fixes and the round-display mirror follow immediately.
    private var demoSpeedPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("演示车速")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Moto.ink)
                Spacer(minLength: 0)
                Text("\(Int(model.demoSpeedKPH.rounded())) km/h")
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Moto.inkSecondary)
            }
            Slider(value: $model.demoSpeedKPH, in: 0 ... 120, step: 5)
                .tint(Moto.ink)
                .accessibilityLabel("演示车速")
                .accessibilityValue("\(Int(model.demoSpeedKPH.rounded())) 公里每小时")
                .accessibilityIdentifier("demo-speed-slider")
        }
        .padding(14)
        .motoCard()
    }

    /// Mirrors the theme selector from the device settings page so a demo ride
    /// can show which round-face theme is active.
    private var demoThemePanel: some View {
        HStack {
            Text("圆屏导航主题")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Moto.ink)
            Spacer(minLength: 0)
            Picker("主题对", selection: Binding(
                get: { model.displayThemePair },
                set: { model.setDisplayThemePair($0) }
            )) {
                // 与首页两张主题卡片的槽位一致：0 = 墨黑、1 = MotoNav。
                Text("墨黑").tag(0)
                Text("MotoNav").tag(1)
            }
            .pickerStyle(.menu)
            .tint(Moto.ink)
            .accessibilityIdentifier("demo-theme-picker")
        }
        .padding(14)
        .motoCard()
    }

    /// Demo-only average-speed zone controls; every change is mirrored on the
    /// round face immediately.
    private var demoZonePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $model.demoZoneEnabled) {
                Text("区间限速")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Moto.ink)
            }
            .tint(Moto.ink)
            .accessibilityIdentifier("demo-zone-toggle")

            if model.demoZoneEnabled {
                zoneSlider(
                    "限速",
                    value: $model.demoZoneLimitKPH,
                    range: 20 ... 120,
                    step: 5,
                    valueText: "\(Int(model.demoZoneLimitKPH.rounded())) km/h",
                    identifier: "demo-zone-limit-slider"
                )
                zoneSlider(
                    "区间距离",
                    value: $model.demoZoneDistanceM,
                    range: 500 ... 5_000,
                    step: 100,
                    valueText: distanceText(model.demoZoneDistanceM),
                    identifier: "demo-zone-distance-slider"
                )
                zoneSlider(
                    "剩余距离",
                    value: $model.demoZoneRemainingM,
                    range: 0 ... max(100, model.demoZoneDistanceM),
                    step: 50,
                    valueText: distanceText(model.demoZoneRemainingM),
                    identifier: "demo-zone-remaining-slider"
                )
            }
        }
        .padding(14)
        .motoCard()
        .animation(.easeInOut(duration: 0.2), value: model.demoZoneEnabled)
    }

    private func zoneSlider(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Moto.inkSecondary)
                Spacer(minLength: 0)
                Text(valueText)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Moto.ink)
            }
            Slider(value: value, in: range, step: step)
                .tint(Moto.ink)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
                .accessibilityIdentifier(identifier)
        }
    }

    private func distanceText(_ meters: Double) -> String {
        meters >= 1_000
            ? String(format: "%.1f km", meters / 1_000)
            : "\(Int(meters.rounded())) m"
    }

    private var mirrorAccessibilityValue: String {
        guard model.navigation.hasNextManeuver else { return model.rideTitle }
        let instruction = model.navigation.instructionText
        let distance = Int(model.navigation.distanceToManeuverM.rounded())
        return instruction.isEmpty ? "\(distance) 米后转向" : "\(distance) 米后，\(instruction)"
    }

    // MARK: Metrics

    private var metrics: some View {
        let items: [(title: String, value: String)] = [
            ("剩余时间", model.rideRemainingDuration),
            ("剩余路程", model.rideRemainingDistance),
            ("预计到达", model.rideArrivalTime),
            ("当前车速", "\(Int((model.navigation.speedMPS * 3.6).rounded())) km/h"),
            ("限速", model.navigation.speedLimitKPH > 0
                ? "\(model.navigation.speedLimitKPH) km/h"
                : "—"),
        ]
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
            ForEach(Array(items.enumerated()), id: \.offset) { pair in
                metric(pair.element.title, pair.element.value)
            }
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 10)
        .motoCard()
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(spacing: 6) {
            Text(value)
                .font(.motoNumeral(.title3, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(Moto.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Moto.inkSecondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)")
    }

    // MARK: Status

    private var statusGrid: some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        return VStack(alignment: .leading, spacing: 10) {
            MotoSectionHeader("连接状态")
            LazyVGrid(columns: columns, spacing: 10) {
                Button { present(.device) } label: {
                    StatusTile(
                        title: "圆屏",
                        value: model.deviceStatusText,
                        systemImage: "circle.circle",
                        color: model.deviceStatusColor
                    )
                }
                .buttonStyle(MotoPressableStyle())
                .accessibilityIdentifier("device-summary-button")
                StatusTile(
                    title: "手机定位",
                    value: model.rideLocationText,
                    systemImage: "location.fill",
                    color: model.navigation.hasUsableFix || model.isDemoActive ? Moto.positive : Moto.caution
                )
                StatusTile(
                    title: "路况",
                    value: model.rideTrafficText,
                    systemImage: "car.side.fill",
                    color: model.navigation.networkName == "online" || model.isDemoActive ? Moto.positive : Moto.inkTertiary
                )
                SurroundingMapStatusTile(store: model.surroundingMap)
            }
        }
    }

    private var endBar: some View {
        Button(action: model.stopNavigation) {
            Label("结束导航", systemImage: "stop.fill")
        }
        .buttonStyle(MotoCriticalButtonStyle())
        .accessibilityLabel("结束导航")
        .accessibilityIdentifier("primary-navigation-action")
        .padding(.horizontal, Moto.gutter)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .background {
            LinearGradient(colors: [Moto.canvas.opacity(0), Moto.canvas], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        }
    }
}

struct StatusTile: View {
    let title: String
    let value: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Moto.ink)
                .frame(width: 34, height: 34)
                .background(Moto.raised, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Moto.inkSecondary)
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(value)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Moto.ink)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .motoCard(radius: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)")
    }
}

private struct SurroundingMapStatusTile: View {
    @ObservedObject var store: SurroundingMapStore

    var body: some View {
        StatusTile(
            title: "周边地图",
            value: store.statusText,
            systemImage: "map.fill",
            color: Moto.inkTertiary
        )
    }
}
