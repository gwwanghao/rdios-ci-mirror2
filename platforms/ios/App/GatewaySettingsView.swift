import MotoNavigationCore
import SwiftUI

/// AMap key setup presented as its own sheet (first-run card on home).
struct GatewaySettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GatewaySettingsForm(model: model)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }.disabled(model.isUpdatingGateway)
                    }
                }
        }
        .background(Moto.canvas.ignoresSafeArea())
        .interactiveDismissDisabled(model.isUpdatingGateway)
    }
}

/// The form itself; pushed from Settings or embedded in the sheet above.
/// Saving dismisses whichever container it is in.
struct GatewaySettingsForm: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey = ""
    @State private var message: String?
    @State private var messageIsPositive = false
    @State private var isChecking = false
    @State private var checkTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    MotoRowIcon(systemImage: "key.fill")
                    Text("高德 Key")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Moto.ink)
                    Text("填写高德开放平台的 Web 服务 Key，就能直接搜索地点、规划路线，不需要再部署导航网关。")
                        .font(.subheadline)
                        .foregroundStyle(Moto.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))

            Section {
                TextField("32 位字母或数字", text: $apiKey, axis: .vertical)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    .accessibilityIdentifier("amap-key-field")
                    .disabled(model.isUpdatingGateway)
            } header: {
                Text("Web 服务 Key")
            } footer: {
                Text("在 console.amap.com 创建「Web 服务」类型的 Key，直接粘贴到上面即可。")
            }

            Section {
                Button {
                    checkKey()
                } label: {
                    HStack {
                        Label("测试 Key", systemImage: "antenna.radiowaves.left.and.right")
                        if isChecking { Spacer(); ProgressView() }
                    }
                }
                .disabled(isChecking || model.isUpdatingGateway || apiKey.isEmpty)
                .accessibilityIdentifier("amap-key-check-button")
                if let message {
                    Label {
                        Text(message)
                            .accessibilityIdentifier("amap-key-status-message")
                    } icon: {
                        Image(systemName: messageIsPositive ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(messageIsPositive ? Moto.positive : Moto.caution)
                    }
                    .font(.subheadline)
                    .foregroundStyle(Moto.inkSecondary)
                }
            } footer: {
                Text("测试只检查 Key 是否有效，不会产生导航费用。")
            }

            Section {
                Label("保存后立即生效。更换 Key 会清空当前搜索。", systemImage: "arrow.triangle.2.circlepath")
                Label("Key 只保存在手机上；地点搜索和路线请求会直接发往高德服务器。", systemImage: "lock.shield")
                if model.isNavigationActive {
                    Label("请先结束导航，再更换 Key。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Moto.caution)
                }
            }
            .font(.footnote)
            .foregroundStyle(Moto.inkSecondary)
        }
        .motoCanvas()
        .navigationTitle("高德 Key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    checkTask?.cancel()
                    isChecking = false
                    Task {
                        do {
                            try await model.saveAmapKey(apiKey)
                            dismiss()
                        } catch {
                            messageIsPositive = false
                            message = error.localizedDescription
                        }
                    }
                }
                .fontWeight(.semibold)
                .disabled(model.isNavigationActive || model.isUpdatingGateway || apiKey.isEmpty)
                .accessibilityIdentifier("amap-key-save-button")
            }
        }
        .onAppear { apiKey = model.amapAPIKey ?? "" }
        .onChange(of: apiKey) { _ in
            checkTask?.cancel()
            isChecking = false
            message = nil
        }
        .onDisappear { checkTask?.cancel() }
    }

    private func checkKey() {
        checkTask?.cancel()
        message = nil
        guard let normalized = AmapKeyConfiguration.normalizedKey(apiKey) else {
            messageIsPositive = false
            message = AmapKeyError.invalidKey.localizedDescription
            return
        }
        isChecking = true
        checkTask = Task { @MainActor in
            defer {
                // Swift 5.7 loses actor isolation inside `defer`.
                let cancelled = Task.isCancelled
                Task { @MainActor in
                    if !cancelled { isChecking = false }
                }
            }
            do {
                _ = try await AmapDirectPlaceProvider.validate(apiKey: normalized)
                try Task.checkCancellation()
                messageIsPositive = true
                message = "Key 可用，可以搜索地点与规划路线。"
            } catch {
                guard !Task.isCancelled else { return }
                messageIsPositive = false
                message = (error as? LocalizedError)?.errorDescription ?? "测试失败，请检查网络后重试。"
            }
        }
    }
}
