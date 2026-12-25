import SwiftUI

/// 车辆信息页。
///
/// 对应 YMOBD 的「仪表盘 / 诊断 / 车辆信息」三块：
///   • 连接 —— 手机连一个 ELM327 蓝牙盒，按 OBD-II Mode 01 轮询 PID；
///   • 实时数据 —— 按功能分组（发动机 / 燃油 / 进气 / 排放 / 冷却 / 电气 / 行驶）
///     列出标准 PID，读到的显示数值，车辆不支持的显示 "--"；
///   • 诊断 —— Mode 03 读故障码、Mode 04 清故障码、PID 41 就绪状态；
///   • 车辆信息 —— 品牌 / 车型 / 年款 / 燃油类型 / VIN 等档案，可落盘；
///   • 油耗 —— 瞬时 / 怠速 / 本次 / 平均 / 长期，外加累计油量与里程。
///
/// 圆屏本身没有 OBD 口，这里同时提供「在圆屏显示车辆信息」开关：开着的話
/// 转速 / 车速 / 水温 / 电压 / 油量 / 故障码数量会由手机每秒推给圆屏。
struct VehicleInfoView: View {
    @ObservedObject var model: AppModel

    /// 档案编辑用本地草稿，点「保存」才落到 AppModel 与磁盘。
    @State private var draft = VehicleProfile()
    /// 档案草稿是否已经从 AppModel 载入过。
    @State private var draftLoaded = false
    /// 展开显示的功能分组。
    @State private var expanded: Set<OBDFunction> = [.engine]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                connectionCard
                roundFieldsCard
                profileCard
                dashboardCard
                diagnosticCard
                fuelCard
            }
            .padding(.horizontal, Moto.gutter)
            .padding(.vertical, 18)
        }
        .motoCanvas()
        .navigationTitle("车辆信息")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !draftLoaded {
                draft = model.vehicleProfile
                draftLoaded = true
            }
        }
        .onReceive(model.$vehicleProfile) { profile in
            // 协议名 / 适配器版本是盒子里读回来的，别把用户正在改的草稿冲掉。
            if profile.brand != draft.brand || profile.model != draft.model {
                draft = profile
                draftLoaded = true
            }
        }
    }

    // MARK: - 连接

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            MotoSectionHeader("OBD 连接")
            HStack(spacing: 14) {
                MotoRowIcon(systemImage: "wave.3.right.circle",
                            tint: model.obd.status.isReady ? Moto.positive : Moto.ink)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.obd.status.text)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Moto.ink)
                    Text(connectionDetail)
                        .font(.footnote)
                        .foregroundStyle(Moto.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button {
                    if model.obd.status.isReady {
                        model.obd.disconnect()
                    } else {
                        model.obd.connect()
                    }
                } label: {
                    Text(model.obd.status.isReady ? "断开" : "连接")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Moto.raised, in: Capsule())
                        .foregroundStyle(Moto.ink)
                }
                .buttonStyle(.plain)
            }
            if !model.obd.availableDevices.isEmpty {
                Divider().opacity(0.4)
                Text("附近设备：" + model.obd.availableDevices.joined(separator: "、"))
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("圆屏没有 OBD 口：手机自己连 ELM327 蓝牙盒读数据，再推给圆屏显示。适配器需要支持蓝牙透传（FEF4/FEF5、FEE1/FEE9、FEA1/FEA9、F0F0 等常见通道）。")
                .font(.footnote)
                .foregroundStyle(Moto.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .motoCard()
    }

    private var connectionDetail: String {
        if model.obd.status.isReady {
            var parts: [String] = []
            if !model.obd.protocolName.isEmpty { parts.append(model.obd.protocolName) }
            if !model.obd.adapterVersion.isEmpty { parts.append(model.obd.adapterVersion) }
            if parts.isEmpty { return "已连接，正在轮询 PID" }
            return parts.joined(separator: " · ")
        }
        return "支持 OBD-II 的车：用 ELM327 蓝牙盒插在诊断口"
    }

    // MARK: - 圆屏显示字段

    /// 12-25（需求 5）：勾选圆屏「车辆信息」详情页要显示哪些字段。
    ///
    /// 「是否在圆屏显示车辆信息」这个开关已经移到「首页展示项」里（需求 2），
    /// 这里只管显示哪些字段——勾上的会在圆屏设置页的二级详情里逐行显示。
    private var roundFieldsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            MotoSectionHeader("圆屏显示字段")
            Text("圆屏设置页 → 车辆信息 → 二级详情里会逐行显示下面勾选的字段。")
                .font(.footnote)
                .foregroundStyle(Moto.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(Array(VehicleField.allCases.enumerated()), id: \.element.id) { index, field in
                    Toggle(isOn: Binding(
                        get: { model.obdFieldMask & field.rawValue != 0 },
                        set: { on in
                            var mask = model.obdFieldMask
                            if on {
                                mask |= field.rawValue
                            } else {
                                mask &= ~field.rawValue
                            }
                            model.setObdFieldMask(mask)
                        }
                    )) {
                        HStack(spacing: 12) {
                            Text(field.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(Moto.ink)
                            Spacer(minLength: 8)
                            Text(field.unit)
                                .font(.footnote)
                                .foregroundStyle(Moto.inkTertiary)
                        }
                    }
                    .font(.body)
                    if index < VehicleField.allCases.count - 1 {
                        Divider().opacity(0.35)
                    }
                }
            }
            Button {
                model.setObdFieldMask(VehicleField.all)
            } label: {
                Text("全选")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Moto.caution)
            }
            .buttonStyle(.plain)
            .disabled(model.obdFieldMask == VehicleField.all)
        }
        .padding(16)
        .motoCard()
    }

    // MARK: - 车辆档案

    private var profileCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            MotoSectionHeader("车辆信息")
            profileField("品牌", text: $draft.brand)
            profileField("车型", text: $draft.model)
            profileField("年款", text: $draft.year)
            profileField("燃油类型", text: $draft.fuelType,
                         placeholder: "汽油 / 柴油 / 混动 / 电")
            profileField("车架号 VIN", text: $draft.vin)
            profileField("其它信息", text: $draft.extra,
                         placeholder: "发动机 / ECU 编号等")
            Button {
                model.updateVehicleProfile(draft)
            } label: {
                Text("保存车辆信息")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Moto.ink, in: RoundedRectangle(cornerRadius: Moto.controlRadius,
                                                                style: .continuous))
                    .foregroundStyle(Moto.onInk)
            }
            .buttonStyle(.plain)
            Text("燃油类型会影响油耗换算（柴油密度与汽油不同），总里程、累计油量等长期数据会一起保存在本机。")
                .font(.footnote)
                .foregroundStyle(Moto.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .motoCard()
    }

    private func profileField(_ title: String, text: Binding<String>,
                              placeholder: String = "") -> some View {
        HStack(spacing: 14) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Moto.inkSecondary)
                .frame(width: 82, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(Moto.ink)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - 实时数据

    private var dashboardCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            MotoSectionHeader("实时数据")
            if model.obd.samples.isEmpty {
                Text("还没有数据。连上 OBD 盒后这里会按功能分组列出标准 PID 的实时数值。")
                    .font(.footnote)
                    .foregroundStyle(Moto.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(OBDFunction.allCases) { group in
                groupSection(group)
            }
        }
        .padding(16)
        .motoCard()
    }

    /// 一个功能分组：折叠头 + 展开后的 PID 明细。拆成独立函数是为了让
    /// 编译器能在合理时间内推完这个视图。
    @ViewBuilder
    private func groupSection(_ group: OBDFunction) -> some View {
        let list = items(in: group)
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                groupHeader(group, list: list)
                if expanded.contains(group) {
                    pidList(list)
                }
            }
        }
    }

    private func groupHeader(_ group: OBDFunction, list: [OBDSample]) -> some View {
        Button {
            if expanded.contains(group) {
                expanded.remove(group)
            } else {
                expanded.insert(group)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: group.symbol)
                    .font(.body.weight(.bold))
                    .foregroundStyle(Moto.inkSecondary)
                    .frame(width: 20)
                Text(group.rawValue)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(Moto.ink)
                Spacer(minLength: 8)
                Text("\(supportedCount(in: group))/\(list.count)")
                    .font(.caption)
                    .foregroundStyle(Moto.inkTertiary)
                Image(systemName: expanded.contains(group)
                      ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Moto.inkTertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func pidList(_ list: [OBDSample]) -> some View {
        VStack(spacing: 0) {
            ForEach(list, id: \.pid) { item in
                pidRow(item)
                if item.pid != list.last?.pid {
                    Divider().opacity(0.35)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// 分组里的 PID 列表：已读到 / 已确认不支持的用实测值，其余按目录补齐（显示 --）。
    private func items(in group: OBDFunction) -> [OBDSample] {
        var result: [OBDSample] = []
        for pid in OBDPIDCatalog.all where pid.group == group {
            if let sample = model.obd.samples[pid.id] {
                result.append(sample)
            } else if let missing = OBDSample.missing(pid.id) {
                result.append(missing)
            }
        }
        return result
    }

    private func supportedCount(in group: OBDFunction) -> Int {
        items(in: group).filter { $0.supported }.count
    }

    private func pidRow(_ item: OBDSample) -> some View {
        HStack(spacing: 10) {
            Text(item.name)
                .font(.body.weight(.semibold))
                .foregroundStyle(Moto.ink)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(item.supported ? item.text : "--")
                .font(.title3.monospacedDigit().weight(.bold))
                .foregroundStyle(item.supported ? Moto.ink : Moto.inkTertiary)
            Text(item.unit)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Moto.inkSecondary)
                .frame(width: 40, alignment: .leading)
        }
        .padding(.vertical, 9)
    }

    // MARK: - 诊断

    private var diagnosticCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            MotoSectionHeader("故障诊断")
            HStack(spacing: 10) {
                actionButton("读取故障码", "magnifyingglass") {
                    model.obd.readDTC()
                }
                actionButton("就绪状态", "checkmark.seal") {
                    model.obd.readReadiness()
                }
                actionButton("清除故障码", "trash", destructive: true) {
                    model.obd.clearDTC()
                }
            }
            .disabled(!model.obd.status.isReady)

            if model.obd.dtcCodes.isEmpty {
                Label("没有故障码", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(Moto.positive)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.obd.dtcCodes) { code in
                        HStack(spacing: 10) {
                            Text(code.code)
                                .font(.footnote.monospaced().weight(.semibold))
                                .foregroundStyle(Moto.critical)
                            Text(code.title)
                                .font(.footnote)
                                .foregroundStyle(Moto.ink)
                            Spacer(minLength: 8)
                            Text(code.system)
                                .font(.caption)
                                .foregroundStyle(Moto.inkSecondary)
                        }
                        .padding(.vertical, 7)
                        if code.id != model.obd.dtcCodes.last?.id {
                            Divider().opacity(0.35)
                        }
                    }
                }
            }

            if !model.obd.readiness.monitors.isEmpty {
                Divider().opacity(0.4)
                readinessSection
            }
        }
        .padding(16)
        .motoCard()
    }

    /// 就绪状态：MIL 指示 + 8 个监控项完成情况。
    private var readinessSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: model.obd.readiness.milOn
                      ? "exclamationmark.triangle.fill" : "checkmark.seal")
                    .foregroundStyle(model.obd.readiness.milOn ? Moto.critical : Moto.positive)
                Text(model.obd.readiness.milOn ? "故障指示灯亮着" : "故障指示灯正常")
                    .font(.body.weight(.bold))
                    .foregroundStyle(model.obd.readiness.milOn ? Moto.critical : Moto.positive)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8),
                                GridItem(.flexible(), spacing: 8)],
                      spacing: 8) {
                ForEach(model.obd.readiness.monitors) { monitor in
                    HStack(spacing: 6) {
                        Image(systemName: monitor.complete
                              ? "checkmark.circle.fill" : "circle")
                            .font(.caption)
                            .foregroundStyle(monitor.complete ? Moto.positive : Moto.inkTertiary)
                        Text(monitor.name)
                            .font(.caption)
                            .foregroundStyle(Moto.ink)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private func actionButton(_ title: String, _ systemImage: String,
                              destructive: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                Text(title)
                    .font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Moto.raised, in: RoundedRectangle(cornerRadius: 14,
                                                          style: .continuous))
            .foregroundStyle(destructive ? Moto.critical : Moto.ink)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 油耗

    private var fuelCard: some View {
        let economy = model.fuelEconomy
        return VStack(alignment: .leading, spacing: 12) {
            MotoSectionHeader("油耗统计")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8),
                                GridItem(.flexible(), spacing: 8)],
                      spacing: 10) {
                fuelTile("瞬时油耗", model.obdInstantFuelLph > 0
                         ? String(format: "%.1f L/h", model.obdInstantFuelLph) : "--")
                fuelTile("怠速油耗", economy.idleLph > 0
                         ? String(format: "%.1f L/h", economy.idleLph) : "--")
                fuelTile("本次油耗", economy.tripL100km > 0
                         ? String(format: "%.1f L/100km", economy.tripL100km) : "--")
                fuelTile("平均油耗", economy.averageL100km > 0
                         ? String(format: "%.1f L/100km", economy.averageL100km) : "--")
                fuelTile("长期油耗", economy.lifetimeL100km > 0
                         ? String(format: "%.1f L/100km", economy.lifetimeL100km) : "--")
                fuelTile("平均速度", economy.averageSpeedKph > 0
                         ? String(format: "%.0f km/h", economy.averageSpeedKph) : "--")
            }
            VStack(spacing: 0) {
                ForEach(economyRows(economy), id: \.0) { row in
                    statRow(row.0, row.1)
                    Divider().opacity(0.35)
                }
            }
            Text("油耗优先用 015E（ECU 直读的燃油速率，车厂已做过修正），老车不支持时回退到 0110 空气流量换算：车速积分里程、油耗率积分油量，怠速（车速为 0 且发动机在转）单独记。")
                .font(.footnote)
                .foregroundStyle(Moto.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .motoCard()
    }

    /// 累计类数据：标题 + 数值。做成数组交给 ForEach 是因为 ViewBuilder
    /// 一个 block 最多只吃 10 个子视图，直接堆 14 行会编不过。
    private func economyRows(_ economy: OBDFuelEconomy) -> [(String, String)] {
        [
            ("本次里程", String(format: "%.1f km", economy.tripDistanceKm)),
            ("本次耗油", String(format: "%.2f L", economy.tripFuelL)),
            ("累计里程", String(format: "%.1f km", economy.totalDistanceKm)),
            ("累计耗油", String(format: "%.2f L", economy.totalFuelL)),
            ("怠速时长", String(format: "%.0f 分钟", economy.idleTimeS / 60)),
            ("长期里程", String(format: "%.1f km", economy.lifetimeDistanceKm)),
        ]
    }

    private func fuelTile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Moto.inkSecondary)
            Text(value)
                .font(.title3.monospacedDigit().weight(.bold))
                .foregroundStyle(Moto.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Moto.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func statRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(Moto.inkSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.body.monospacedDigit().weight(.bold))
                .foregroundStyle(Moto.ink)
        }
        .padding(.vertical, 8)
    }
}
