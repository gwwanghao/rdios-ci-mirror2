import AVFoundation
import PhotosUI
import SwiftUI
import UIKit

struct CustomIconRef: Identifiable {
    let group: Int
    let slot: Int
    var id: String { "\(group)-\(slot)" }
}

/// 自定义系统图标：设置/音乐/导航/等待链接/天气/车辆信息 六个入口，最多预上传 3 组，选一组推圆屏。
/// 图标抽帧复用 CarouselStore 的 200×200 规格。表情视频另走「表情视频」入口
/// （CustomFaceSettingsView），两者互不影响，各自单独同步。
struct CustomIconSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var editingIcon: CustomIconRef?
    @State private var syncError: String?

    var body: some View {
        IconGroupsView(model: model,
                       editingIcon: $editingIcon,
                       syncError: $syncError)
            .motoCanvas()
            .navigationTitle("自定义系统图标")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $editingIcon) { ref in
                CustomIconPicker(group: ref.group, slot: ref.slot) {
                    model.syncCustomIconsToDisplay()
                }
            }
            .onReceive(model.$customAssetSyncError) { syncError = $0 }
    }
}

/// 表情视频：固件预制表情已下线，这里传 3 段不超过 5 秒的视频，可自由剪裁起点/片段。
/// 抽帧规格是 128×128、10fps、最多 50 帧
/// （CustomAssetStore.faceSide / faceFPS / maxFaceFrames）。
struct CustomFaceSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var editingFace: Int?
    @State private var syncError: String?

    var body: some View {
        FaceVideosView(model: model,
                       editingFace: $editingFace,
                       syncError: $syncError)
            .motoCanvas()
            .navigationTitle("表情视频")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: Binding(
                get: { editingFace.map { FaceRef(id: $0) } },
                set: { editingFace = $0?.id }
            )) { ref in
                CustomFacePicker(slot: ref.id) {
                    model.syncCustomFacesToDisplay()
                }
            }
            .onReceive(model.$customAssetSyncError) { syncError = $0 }
    }

    private struct FaceRef: Identifiable {
        let id: Int
    }
}

// MARK: - 入口图标组

private struct IconGroupsView: View {
    @ObservedObject var model: AppModel
    @Binding var editingIcon: CustomIconRef?
    @Binding var syncError: String?
    @State private var selectedGroup = CustomAssetStore.selectedGroup
    @State private var refreshID = UUID()

    var body: some View {
        List {
            Section {
                Picker("推送哪一组", selection: $selectedGroup) {
                    ForEach(0 ..< CustomAssetStore.groupCount, id: \.self) { group in
                        Text("第 \(group + 1) 组\(CustomAssetStore.groupHasAny(group) ? " · 有内容" : "")")
                            .tag(group)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: selectedGroup) { newValue in
                    CustomAssetStore.selectedGroup = newValue
                    model.syncCustomIconsToDisplay()
                }
            } header: {
                Text("选择一组推送到圆屏")
            } footer: {
                Text("最多预上传 3 组，每组为设置、音乐、导航、等待链接、天气、车辆信息六个入口各准备一张图标。选中某组后点「同步」把它推到圆屏；圆屏掉电后仍会保留。")
            }

            ForEach(0 ..< CustomAssetStore.groupCount, id: \.self) { group in
                Section {
                    ForEach(0 ..< CustomAssetStore.iconSlotCount, id: \.self) { slot in
                        Button {
                            editingIcon = .init(group: group, slot: slot)
                        } label: {
                            HStack(spacing: 12) {
                                if let preview = CustomAssetStore.iconPreview(group: group, slot: slot) {
                                    Image(uiImage: preview)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 44, height: 44)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                } else {
                                    Image(systemName: "plus.circle")
                                        .font(.system(size: 26, weight: .light))
                                        .foregroundStyle(Moto.inkSecondary)
                                        .frame(width: 44, height: 44)
                                }
                                Text(CustomAssetStore.iconSlotNames[slot])
                                    .foregroundStyle(Moto.ink)
                                Spacer()
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                CustomAssetStore.clearIcon(group: group, slot: slot)
                                refreshID = UUID()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("第 \(group + 1) 组")
                }
            }

            Section {
                Button {
                    model.syncCustomIconsToDisplay()
                } label: {
                    HStack {
                        Text("同步到圆屏")
                        Spacer()
                        if model.isSyncingCustomAssets {
                            ProgressView(value: model.customAssetSyncProgress)
                                .frame(width: 90)
                                .tint(Moto.ink)
                        }
                    }
                }
                .disabled(!model.deviceReady || model.isSyncingCustomAssets)
                if let syncError {
                    Text(syncError)
                        .font(.footnote)
                        .foregroundStyle(Moto.critical)
                }
            }
        }
        .listStyle(.insetGrouped)
        .id(refreshID)
        .onAppear { selectedGroup = CustomAssetStore.selectedGroup }
    }
}

/// 选一张照片 → 居中裁 200×200 → 存为某组某槽的静态图标。
private struct CustomIconPicker: View {
    let group: Int
    let slot: Int
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 220, height: 220)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 2))
                    Button("使用这张图") {
                        guard let cg = image.cgImage,
                              let frames = CarouselStore.rgb565(from: cg) else {
                            failed = true
                            return
                        }
                        CustomAssetStore.saveIcon(group: group, slot: slot,
                                                  frames: frames, preview: image)
                        onSaved()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .frame(minHeight: 46)
                    .buttonStyle(.borderedProminent)
                    .tint(Moto.ink)
                } else {
                    Image(systemName: "photo.stack")
                        .font(.system(size: 56, weight: .light))
                        .foregroundStyle(Moto.inkSecondary)
                    Text("为「\(CustomAssetStore.iconSlotNames[slot])」选一张图标")
                        .font(.subheadline)
                        .foregroundStyle(Moto.inkSecondary)
                    PhotosPicker(selection: $item, matching: .images) {
                        Text("从相册选择")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 22)
                            .frame(minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Moto.ink)
                    if failed {
                        Text("无法读取这张照片，请换一张。")
                            .font(.footnote)
                            .foregroundStyle(Moto.critical)
                    }
                    Text("图标会居中裁成 200 × 200 推送到圆屏入口。")
                        .font(.caption2)
                        .foregroundStyle(Moto.inkTertiary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(28)
            .navigationTitle("第 \(group + 1) 组 · \(CustomAssetStore.iconSlotNames[slot])")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .onChange(of: item) { newItem in
            guard let newItem else { return }
            Task {
                guard let data = try? await newItem.loadTransferable(type: Data.self),
                      let loaded = UIImage(data: data) else {
                    failed = true
                    return
                }
                image = loaded
            }
        }
    }
}

// MARK: - 表情视频

private struct FaceVideosView: View {
    @ObservedObject var model: AppModel
    @Binding var editingFace: Int?
    @Binding var syncError: String?
    @State private var refreshID = UUID()

    var body: some View {
        List {
            Section {
                ForEach(0 ..< CustomAssetStore.faceCount, id: \.self) { slot in
                    Button {
                        editingFace = slot
                    } label: {
                        HStack(spacing: 12) {
                            if let preview = CustomAssetStore.facePreview(slot) {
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
                                Text("表情 \(slot + 1)")
                                    .foregroundStyle(Moto.ink)
                                if let info = CustomAssetStore.faceInfo(slot) {
                                    // 时长按存盘的帧间隔算：上一代 200×200 素材的
                                    // fps 不一定是 6.4，用常量反算会把时长显示错。
                                    Text("视频 · \(String(format: "%.1f", Double(info.frameCount) * Double(max(info.frameMs, 1)) / 1000.0))s · \(info.frameCount) 帧\(info.side == CustomAssetStore.faceSide ? "" : " · \(info.side) 旧尺寸")")
                                        .font(.subheadline)
                                        .foregroundStyle(Moto.inkSecondary)
                                } else {
                                    Text("上传一段视频")
                                        .font(.subheadline)
                                        .foregroundStyle(Moto.inkSecondary)
                                }
                            }
                            Spacer()
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            CustomAssetStore.clearFace(slot)
                            refreshID = UUID()
                            model.syncCustomFacesToDisplay()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("表情视频（3 段）")
            } footer: {
                Text("上传后固件预制表情将被替换。每段视频不超过 5 秒，可自由选择起点与片段，手机抽帧后发到圆屏循环播放。")
            }

            Section {
                Button {
                    model.syncCustomFacesToDisplay()
                } label: {
                    HStack {
                        Text("同步到圆屏")
                        Spacer()
                        if model.isSyncingCustomAssets {
                            ProgressView(value: model.customAssetSyncProgress)
                                .frame(width: 90)
                                .tint(Moto.ink)
                        }
                    }
                }
                .disabled(!model.deviceReady || model.isSyncingCustomAssets)
                if let syncError {
                    Text(syncError)
                        .font(.footnote)
                        .foregroundStyle(Moto.critical)
                }
            }
        }
        .listStyle(.insetGrouped)
        .id(refreshID)
    }
}

/// 选视频 → 拖动滑杆剪裁起点/片段 → 抽帧存为某槽表情。
private struct CustomFacePicker: View {
    let slot: Int
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?
    @State private var videoURL: URL?
    @State private var duration: Double = 0
    @State private var start: Double = 0
    @State private var rendering = false
    @State private var failed = false

    private var window: Double { min(5.0, max(0.25, duration - start)) }

    var body: some View {
        NavigationStack {
            Group {
                if let videoURL {
                    VStack(spacing: 16) {
                        Text("拖动滑杆选择起点，截取最多 5 秒")
                            .font(.footnote)
                            .foregroundStyle(Moto.inkSecondary)
                        if duration > 0 {
                            Slider(value: Binding(
                                get: { start },
                                set: { start = min($0, max(0, duration - 0.25)) }
                            ), in: 0 ... max(0.001, duration - 0.25))
                            .tint(Moto.ink)
                            .padding(.horizontal, 28)
                            HStack {
                                Text("起点 \(String(format: "%.1f", start))s")
                                Spacer()
                                Text("片段 \(String(format: "%.1f", window))s · 约 \(Int((window * CustomAssetStore.faceFPS).rounded())) 帧")
                            }
                            .font(.caption)
                            .foregroundStyle(Moto.inkSecondary)
                            .padding(.horizontal, 28)
                            Button {
                                guard !rendering else { return }
                                rendering = true
                                Task {
                                    do {
                                        let result = try await CustomAssetStore.renderFaceFrames(
                                            url: videoURL, start: start, window: window)
                                        let clip = try? Data(contentsOf: videoURL)
                                        CustomAssetStore.saveFace(
                                            slot: slot, frames: result.frames,
                                            preview: result.preview, video: clip,
                                            frameCount: result.frameCount,
                                            frameMs: result.frameMs)
                                        onSaved()
                                        dismiss()
                                    } catch {
                                        failed = true
                                    }
                                    rendering = false
                                }
                            } label: {
                                Text(rendering ? "正在抽帧…" : "使用这段片段")
                                    .fontWeight(.semibold)
                                    .frame(maxWidth: 260, minHeight: 46)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Moto.ink)
                            .disabled(rendering)
                        } else if failed {
                            Text("无法读取这段视频，请换一段。")
                                .font(.footnote)
                                .foregroundStyle(Moto.critical)
                        } else {
                            ProgressView()
                        }
                    }
                } else {
                    VStack(spacing: 18) {
                        Image(systemName: "video.badge.plus")
                            .font(.system(size: 56, weight: .light))
                            .foregroundStyle(Moto.inkSecondary)
                        Text("为表情 \(slot + 1) 选一段不超过 5 秒的视频")
                            .font(.subheadline)
                            .foregroundStyle(Moto.inkSecondary)
                            .multilineTextAlignment(.center)
                        PhotosPicker(selection: $item, matching: .videos) {
                            Text("从相册选择视频")
                                .fontWeight(.semibold)
                                .padding(.horizontal, 22)
                                .frame(minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Moto.ink)
                        if failed {
                            Text("无法读取这个视频，请换一段。")
                                .font(.footnote)
                                .foregroundStyle(Moto.critical)
                        }
                    }
                    .padding(28)
                }
            }
            .navigationTitle("表情 \(slot + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .onChange(of: item) { newItem in
            guard let newItem else { return }
            failed = false
            Task {
                guard let data = try? await newItem.loadTransferable(type: Data.self) else {
                    failed = true
                    return
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("mov")
                do {
                    try data.write(to: url, options: .atomic)
                    videoURL = url
                    if let seconds = try? await AVURLAsset(url: url).load(.duration) {
                        duration = seconds.seconds
                    }
                } catch {
                    failed = true
                }
            }
        }
    }
}
