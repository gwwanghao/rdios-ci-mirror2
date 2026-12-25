import SwiftUI
import UIKit

/// Route preview: the whole route edge to edge, then a card with the
/// destination and the choices, and one decisive Start button.
struct RoutePreviewScreen: View {
    @ObservedObject var model: AppModel
    let present: (MotoSheet) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let place = model.selectedPlace {
                    map(for: place)
                    card(for: place)
                        .padding(.top, -30)
                }
            }
        }
        .scrollIndicators(.hidden)
        .ignoresSafeArea(edges: .top)
        .background(Moto.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("更换") { model.clearDestination() }
                    .accessibilityLabel("更换目的地")
                    .accessibilityIdentifier("destination-change-button")
            }
        }
        .onChange(of: model.selectedRoutePreviewID) { _ in
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    // MARK: Map

    private func map(for place: PlaceSearchResult) -> some View {
        RouteOverviewMap(
            candidates: model.routePreviewCandidates,
            selectedID: model.selectedRoutePreviewID,
            origin: model.routePreviewOrigin,
            destination: place.location
        )
        .frame(height: mapHeight)
        .overlay(alignment: .bottom) {
            // Melt the map into the card instead of a hard edge.
            LinearGradient(colors: [.clear, Moto.canvas.opacity(0.9)], startPoint: .top, endPoint: .bottom)
                .frame(height: 70)
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("route-preview-map")
        .accessibilityLabel("前往\(place.name)的路线全览")
    }

    // `containerRelativeFrame` is iOS 17 only; the sideload build targets the
    // iOS 16 SDK, so the map is sized from the screen instead.
    private var mapHeight: CGFloat {
        dynamicTypeSize.isAccessibilitySize
            ? UIScreen.main.bounds.height * 0.34
            : UIScreen.main.bounds.height * 0.5
    }

    // MARK: Card

    private func card(for place: PlaceSearchResult) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            destinationHeader(place)

            travelModePicker

            if model.isPlanningRoutePreview {
                planningState
            } else if model.hasRoutePreview {
                VStack(alignment: .leading, spacing: 10) {
                    MotoSectionHeader("选择路线")
                    VStack(spacing: 10) {
                        ForEach(model.routePreviewCandidates) { candidate in
                            RouteOptionCard(
                                candidate: candidate,
                                isSelected: candidate.id == model.selectedRoutePreviewID
                            ) {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                    model.selectRoutePreview(candidate.id)
                                }
                            }
                        }
                    }
                    Text(model.travelMode.previewFooter)
                        .font(.footnote)
                        .foregroundStyle(Moto.inkSecondary)
                        .padding(.horizontal, 4)
                }
                offlineRow
            } else if let failure = model.routePreviewFailure {
                failureState(failure)
            }

            if let failure = model.navigationFailure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(Moto.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Moto.gutter)
        .padding(.top, 26)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            TopRoundedRectangle(radius: 32)
                .fill(Moto.canvas)
        }
    }

    private func destinationHeader(_ place: PlaceSearchResult) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "flag.checkered")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Moto.onInk)
                .frame(width: 44, height: 44)
                .background(Moto.ink, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("从我的位置出发")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Moto.inkSecondary)
                Text(place.name)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Moto.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(place.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Moto.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// 出行方式三选一；切换后立刻按新方式重新算路。
    private var travelModePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            MotoSectionHeader("导航方式")
            HStack(spacing: 10) {
                ForEach(NavigationTravelMode.allCases) { mode in
                    TravelModeChip(mode: mode, isSelected: model.travelMode == mode) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            model.setTravelMode(mode)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("route-preview-travel-mode")
    }

    private var planningState: some View {
        HStack(spacing: 14) {
            ProgressView()
            VStack(alignment: .leading, spacing: 3) {
                Text("正在规划路线")
                    .font(.headline)
                    .foregroundStyle(Moto.ink)
                Text("获取当前位置与实时路况…")
                    .font(.subheadline)
                    .foregroundStyle(Moto.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .motoCard()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("route-preview-loading")
    }

    private func failureState(_ failure: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text("无法规划路线")
                        .font(.headline)
                        .foregroundStyle(Moto.ink)
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(Moto.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Moto.caution)
            }
            HStack(spacing: 10) {
                if model.searchLocationStatus == .permissionDenied {
                    Button("前往设置") { openSystemSettings() }
                        .buttonStyle(MotoSecondaryButtonStyle(compact: true))
                } else {
                    Button("重新规划", action: model.planRoutePreview)
                        .buttonStyle(MotoSecondaryButtonStyle(compact: true))
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .motoCard()
    }

    private var offlineRow: some View {
        Button { present(.maps) } label: {
            HStack(spacing: 14) {
                MotoRowIcon(systemImage: "arrow.down.to.line")
                VStack(alignment: .leading, spacing: 2) {
                    Text("保存沿途地图")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Moto.ink)
                    Text("信号不好的路段，圆屏也有道路参照")
                        .font(.footnote)
                        .foregroundStyle(Moto.inkSecondary)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Moto.inkTertiary)
            }
            .padding(14)
            .motoCard()
        }
        .buttonStyle(MotoPressableStyle())
        .accessibilityIdentifier("map-downloads-button")
    }

    // MARK: Action

    private var actionBar: some View {
        Button(action: model.toggleNavigation) {
            HStack(spacing: 10) {
                if model.isPlanningRoutePreview {
                    ProgressView().tint(Moto.onInk)
                } else {
                    Image(systemName: "location.north.fill")
                }
                Text(model.primaryActionTitle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(MotoPrimaryButtonStyle())
        .disabled(model.selectedPlace == nil || model.isPlanningRoutePreview)
        .accessibilityIdentifier("primary-navigation-action")
        .padding(.horizontal, Moto.gutter)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .background {
            LinearGradient(colors: [Moto.canvas.opacity(0), Moto.canvas], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        }
        .onChange(of: model.isNavigationActive) { active in
            if active { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        }
    }
}

private struct RouteOptionCard: View {
    let candidate: RoutePreviewCandidate
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(candidate.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(isSelected ? Moto.ink : Moto.inkSecondary)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            duration
                            distance
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            duration
                            distance
                        }
                    }
                    HStack(spacing: 6) {
                        Circle().fill(candidate.trafficColor).frame(width: 7, height: 7)
                        Text(candidate.trafficSummary)
                            .font(.subheadline)
                            .foregroundStyle(Moto.inkSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ZStack {
                    Circle()
                        .strokeBorder(isSelected ? Moto.ink : Moto.inkTertiary, lineWidth: isSelected ? 0 : 1.5)
                        .background(Circle().fill(isSelected ? Moto.ink : .clear))
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .heavy))
                            .foregroundStyle(Moto.onInk)
                    }
                }
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            }
            .padding(18)
            .background(Moto.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(isSelected ? Moto.ink : Moto.hairline, lineWidth: isSelected ? 2 : 0.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(MotoPressableStyle())
        .accessibilityIdentifier("route-option-\(candidate.ordinal)")
        .accessibilityLabel("\(candidate.title)，\(candidate.durationText)，\(candidate.distanceText)，\(candidate.trafficSummary)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var duration: some View {
        Text(candidate.durationText)
            .font(.motoNumeral(.title2, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(Moto.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var distance: some View {
        Text(candidate.distanceText)
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(Moto.inkSecondary)
    }
}

/// Rounded top corners only; `UnevenRoundedRectangle` requires iOS 17 but the
/// sideload build targets the iOS 16 SDK.
struct TopRoundedRectangle: Shape {
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + radius, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + radius),
            control: CGPoint(x: rect.maxX, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
