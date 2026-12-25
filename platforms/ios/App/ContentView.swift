import Foundation
import MotoNavigationCore
import SwiftUI

enum MotoScreen: Hashable {
    case routePreview
    case activeNavigation
}

enum MotoSheet: String, Identifiable {
    case device, maps, gateway, display
    var id: String { rawValue }
}

/// One primary flow — destination → route → ride — on a single stack.
/// Everything else (device, maps, settings) is a sheet over it.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var sheet: MotoSheet?
    @State private var launched = false
    /// Leaving the ride screen only hides it. The navigation session keeps
    /// running and a compact live card remains over the rest of the app.
    @State private var navigationMinimized = false

    var body: some View {
        NavigationStack(path: navigationPath) {
            HomeScreen(model: model, present: present)
                .navigationDestination(for: MotoScreen.self) { screen in
                    switch screen {
                    case .routePreview: RoutePreviewScreen(model: model, present: present)
                    case .activeNavigation:
                        ActiveNavigationScreen(
                            model: model,
                            present: present,
                            minimize: {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    navigationMinimized = true
                                }
                            }
                        )
                    }
                }
        }
        .tint(Moto.ink)
        // 174：onChange 在 SwiftUI 更新事务里同步执行。destinationQueryDidChange
        // 会连写 navigationFailure / selectedPlace / placeResults 等多个
        // @Published，等于在同一次事务里让视图树自我失效重算——这正是卡死栈里
        // AttributeGraph 无限递归的成因。全部推迟到下一个 runloop。
        .onChange(of: model.destinationQuery) { _ in
            DispatchQueue.main.async { model.destinationQueryDidChange() }
        }
        .onChange(of: model.isNavigationActive) { _ in
            DispatchQueue.main.async { navigationMinimized = false }
        }
        .onOpenURL { url in
            guard url.scheme == "motogps" else { return }
            sheet = nil
            switch url.host {
            case "device":
                sheet = .device
            case "display":
                // 主屏小组件「首页展示项」：直接打开圆屏页面配置。
                sheet = .display
            case "transport":
                // 主屏小组件点「蓝牙 / Wi-Fi」：由 App 执行真正的通道切换。
                model.toggleTransportFromWidget()
            case "demo":
                navigationMinimized = false
                if !model.isNavigationActive { model.startDemoNavigation() }
            case "place":
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .first(where: { $0.name == "name" })?
                    .value ?? ""
                prepareSearch(prefill: name)
            default:
                prepareSearch(prefill: "")
            }
        }
        .sheet(item: $sheet) { current in
            switch current {
            case .device:
                DeviceSheet(model: model)
            case .display:
                NavigationStack {
                    HomePagesSettingsView(model: model)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { sheet = nil }
                                    .fontWeight(.semibold)
                            }
                        }
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            case .maps:
                MapDownloadsView(
                    store: model.surroundingMap,
                    gatewayBaseURL: model.mapGatewayBaseURL,
                    route: model.mapDownloadRoute,
                    destinationName: model.selectedPlace?.name
                )
            case .gateway:
                GatewaySettingsView(model: model)
            }
        }
        .overlay(alignment: .bottom) {
            if model.isNavigationActive, navigationMinimized {
                FloatingNavigationWindow(model: model) {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        navigationMinimized = false
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: navigationMinimized)
        .overlay {
            if !launched {
                LaunchLoadingView()
                    .transition(.opacity)
            }
        }
        .task {
            // Branded loading screen while the first frame and the 3D hero
            // scene settle, then fade into the app.
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            withAnimation(.easeInOut(duration: 0.5)) { launched = true }
        }
    }

    private func present(_ sheet: MotoSheet) {
        self.sheet = sheet
    }
    private func prepareSearch(prefill: String) {
        if model.isNavigationActive {
            model.stopNavigation()
        }
        if model.selectedPlace != nil {
            model.clearDestination()
        }
        if !prefill.isEmpty {
            model.destinationQuery = prefill
        }
        model.searchFocusRequest += 1
    }

    // Derive the stack from the session instead of synchronizing two mutable
    // paths with onChange. Popping the ride screen now minimizes it instead of
    // ending the session: the round display keeps receiving nav updates while
    // the rider uses the rest of the app.
    private var navigationPath: Binding<[MotoScreen]> {
        Binding(
            get: {
                if model.isNavigationActive {
                    return navigationMinimized ? [] : [.activeNavigation]
                }
                if model.selectedPlace != nil { return [.routePreview] }
                return []
            },
            set: { path in
                if model.isNavigationActive, !path.contains(.activeNavigation) {
                    navigationMinimized = true
                } else if model.selectedPlace != nil, !path.contains(.routePreview) {
                    model.clearDestination()
                }
            }
        )
    }
}

/// Shown for the first moment of a launch so the app never opens on an empty
/// or half-built screen.
private struct LaunchLoadingView: View {
    var body: some View {
        ZStack {
            Moto.canvas.ignoresSafeArea()
            VStack(spacing: 16) {
                MotoAppGlyph()
                    .frame(width: 84, height: 84)
                Text("roundDisplay")
                    .font(.system(.title3, weight: .heavy).width(.expanded))
                    .foregroundStyle(Moto.ink)
                ProgressView()
                    .tint(Moto.inkSecondary)
                    .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在打开 roundDisplay")
    }
}

/// Compact live ride card shown after the ride screen is minimized. Tapping it
/// restores the full screen; dragging keeps it out of the way of the page below.
private struct FloatingNavigationWindow: View {
    @ObservedObject var model: AppModel
    let restore: () -> Void

    @GestureState private var dragTranslation: CGSize = .zero
    @State private var restingOffset: CGSize = .zero

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(model.rideStatusColor.opacity(0.14))
                Image(systemName: maneuverSymbol)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(model.rideStatusColor)
            }
            .frame(width: 46, height: 46)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.rideTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Moto.inkSecondary)
                    if model.isDemoActive {
                        Text("演示")
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(Moto.inkSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Moto.ink.opacity(0.08), in: Capsule())
                    }
                    Circle()
                        .fill(model.deviceStatusColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(instructionText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Moto.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                if !metricsText.isEmpty {
                    Text(metricsText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Moto.inkSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.up")
                .font(.caption.weight(.bold))
                .foregroundStyle(Moto.inkTertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 12)
        .background(
            Moto.surface.opacity(0.95),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Moto.hairline, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture(perform: restore)
        .simultaneousGesture(dragGesture)
        .offset(
            x: restingOffset.width + dragTranslation.width,
            y: restingOffset.height + dragTranslation.height
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("轻点返回完整导航页面")
        .accessibilityAction(.default, restore)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragTranslation) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                restingOffset.width = min(
                    max(restingOffset.width + value.translation.width, -140),
                    140
                )
                restingOffset.height = min(
                    max(restingOffset.height + value.translation.height, -420),
                    0
                )
            }
    }

    private var maneuverSymbol: String {
        if model.navigationFailure != nil { return "exclamationmark.triangle.fill" }
        if model.navigation.stateName == "arrived" { return "flag.checkered" }
        if model.navigation.hasNextManeuver {
            return RoundFace.maneuverSymbol(model.navigation.maneuverTypeName)
        }
        return model.isDemoActive ? "play.fill" : "location.north.fill"
    }

    private var instructionText: String {
        if let failure = model.navigationFailure, !failure.isEmpty {
            return failure
        }
        let navigation = model.navigation
        if navigation.stateName == "arrived" { return "已到达目的地" }
        if navigation.hasNextManeuver {
            let instruction = navigation.instructionText.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            return instruction.isEmpty
                ? "\(maneuverDistanceText)后转向"
                : "\(maneuverDistanceText)后 \(instruction)"
        }
        return model.isDemoActive ? "演示行驶中" : "等待导航指引"
    }

    private var maneuverDistanceText: String {
        let meters = max(0, model.navigation.distanceToManeuverM)
        if meters >= 1_000 {
            return String(format: "%.1f km", meters / 1_000)
        }
        return "\(Int((meters / 5).rounded()) * 5) m"
    }

    private var metricsText: String {
        var parts: [String] = []
        if model.hasRideEstimate {
            parts.append("剩余 \(model.rideRemainingDuration)")
            parts.append(model.rideRemainingDistance)
        }
        let speed = Int((model.navigation.speedMPS * 3.6).rounded())
        if speed > 0 { parts.append("\(speed) km/h") }
        return parts.joined(separator: " · ")
    }
}
