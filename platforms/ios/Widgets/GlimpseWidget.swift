import SwiftUI
import UIKit
import WidgetKit

private let appGroupIdentifier = "group.org.example.motogps"
private let recentPlacesKey = "MotoGPS.RecentPlaces.v1"

/// Only the fields the widget needs; the app stores more per place.
struct SharedPlace: Decodable, Identifiable {
    let id: String
    let name: String
}

struct RecentEntry: TimelineEntry {
    let date: Date
    let places: [SharedPlace]
}

struct RecentProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecentEntry {
        RecentEntry(date: Date(), places: [])
    }

    func getSnapshot(in context: Context, completion: @escaping (RecentEntry) -> Void) {
        completion(RecentEntry(date: Date(), places: loadPlaces()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RecentEntry>) -> Void) {
        // The app reloads timelines whenever recent places change.
        completion(Timeline(entries: [RecentEntry(date: Date(), places: loadPlaces())], policy: .never))
    }

    private func loadPlaces() -> [SharedPlace] {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = defaults.data(forKey: recentPlacesKey),
              let places = try? JSONDecoder().decode([SharedPlace].self, from: data)
        else { return [] }
        return Array(places.prefix(3))
    }
}

/// Dark dashboard in the spirit of car-control widgets: identity on top,
/// large action tiles in the middle, recent destination underneath.
struct MiniRoundDisplayWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: RecentEntry

    var body: some View {
        ZStack {
            Color.white
            Group {
                if family == .systemMedium {
                    medium
                } else {
                    small
                }
            }
            .scaleEffect(0.85)
        }
        .foregroundStyle(.black)
    }

    private var medium: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                controlTile(icon: "magnifyingglass", title: "导航", url: searchURL, height: 64)
                controlTile(icon: "square.grid.2x2", title: "展示项", url: displayURL, height: 64)
                // 画面通道：小组件本身没有交互按钮（iOS 16），点了唤起 App 执行。
                controlTile(
                    icon: channelIsWiFi ? "wifi" : "antenna.radiowaves.left.and.right",
                    title: channelIsWiFi ? "Wi-Fi" : "蓝牙",
                    url: transportURL,
                    height: 64
                )
            }
            recentLine
        }
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 当前画面通道：App 每次切换会写进 App Group，这里只读。
    private var channelIsWiFi: Bool {
        UserDefaults(suiteName: appGroupIdentifier)?
            .bool(forKey: "rounddisplay.channelWiFi") ?? false
    }

    private var small: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                controlTile(icon: "magnifyingglass", title: "导航", url: searchURL, height: 56)
                controlTile(icon: "square.grid.2x2", title: "展示项", url: displayURL, height: 56)
            }
            recentLine
        }
        .padding(.horizontal, 1)
    }

    private var recentLine: some View {
        HStack(spacing: 6) {
            Image(systemName: entry.places.isEmpty ? "circle.dashed" : "mappin.circle.fill")
                .font(.system(size: 12))
            Text(entry.places.first?.name ?? "搜索过的地点会出现在这里")
                .font(.system(size: 12))
                .lineLimit(1)
        }
        .foregroundStyle(Color.black.opacity(0.45))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func controlTile(icon: String, title: String, url: URL, height: CGFloat) -> some View {
        Link(destination: url) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: height > 55 ? 22 : 19, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.black)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.black.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.05), lineWidth: 1)
            )
        }
    }

    private var searchURL: URL { URL(string: "motogps://search")! }
    private var transportURL: URL { URL(string: "motogps://transport/toggle")! }
    private var displayURL: URL { URL(string: "motogps://display")! }
}

@main
struct MiniRoundDisplayWidgetBundle: WidgetBundle {
    var body: some Widget {
        MiniRoundDisplayWidget()
    }
}

struct MiniRoundDisplayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MiniRoundDisplayWidget", provider: RecentProvider()) { entry in
            MiniRoundDisplayWidgetView(entry: entry)
                .padding(4)
        }
        .configurationDisplayName("roundDisplay")
        .description("车辆状态与导航快捷入口。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
