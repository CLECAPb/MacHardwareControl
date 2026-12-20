import SwiftUI
import AppKit

// MARK: - Плитка показателя

struct SwiftUIMetricValue: Identifiable {
    let id: String
    let title: String
    let value: String
    let unit: String
    let available: Bool
}

@available(macOS 13.0, *)
struct MetricTile: View {
    let metric: SwiftUIMetricValue

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(metric.title)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(metric.value)
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(metric.available ? Color.primary : Color(nsColor: .tertiaryLabelColor))
                    .lineLimit(1)
                if !metric.unit.isEmpty {
                    Text(metric.unit)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(metric.title): \(metric.value) \(metric.unit)"))
    }
}

// MARK: - Вкладка «Графика»

@available(macOS 13.0, *)
struct GpuView: View {
    @ObservedObject var model: GpuModel
    var isActive: Bool = true
    @ObservedObject private var language = LanguageManager.shared

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let windowWidth = AppLayout.windowWidth
    private let formHeight = AppLayout.gpuContentHeight

    var body: some View {
        Group {
            if let st = model.status {
                mainForm(st)
            } else {
                loadingView
            }
        }
        .alert(item: $model.alertInfo) { info in
            Alert(
                title: Text(info.title),
                message: Text(info.message),
                dismissButton: .default(Text(L("Понятно", "OK")))
            )
        }
        .onAppear {
            model.start()
        }
    }

    // MARK: Загрузка

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            Text(L("Читаем состояние видеокарт…", "Reading GPU state…"))
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .frame(width: windowWidth, height: formHeight)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: Форма

    private func mainForm(_ st: GpuStatus) -> some View {
        Form {
            Section {
                if model.devices.isEmpty {
                    Text(L("Видеокарты не найдены", "No GPUs found"))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.devices) { device in
                        gpuRow(device, stats: st.stat(for: device.id))
                    }
                }

                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
                    spacing: 8
                ) {
                    ForEach(metrics(st)) { metric in
                        MetricTile(metric: metric)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text(L("Видеокарты", "GPUs"))
            } footer: {
                Text(monitoringFooter(st))
            }

            if model.modeSupported {
                Section {
                    HStack(spacing: 12) {
                        Text(L("Режим", "Mode"))
                        Spacer(minLength: 8)
                        NativeSegmentedControl(
                            labels: gpuModesInOrder.map { gpuModeShortLabel($0) },
                            tooltips: gpuModesInOrder.map { gpuModeFullLabel($0) },
                            selectedIndex: gpuModesInOrder.firstIndex(where: { $0 == model.selectedMode }),
                            enabled: !model.isBusy
                        ) { index in
                            guard index >= 0, index < gpuModesInOrder.count else { return }
                            model.selectMode(gpuModesInOrder[index])
                        }
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        Text(L("Сейчас", "Current"))
                        Spacer(minLength: 8)
                        if model.isModeApplied {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color(nsColor: .systemGreen))
                                .accessibilityLabel(Text(L("Применено", "Applied")))
                        }
                        Text(model.currentModeText)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text(L("Режим графики", "Graphics mode"))
                } footer: {
                    Text(gpuModeDescription(model.selectedMode))
                }

                Section {
                    HStack(spacing: 8) {
                        Button {
                            model.resetToAuto()
                        } label: {
                            Label(L("Сброс", "Reset"), systemImage: "arrow.counterclockwise")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(!model.canResetToAuto)
                        .help(model.isAutoActive
                              ? L("Автоматическое переключение уже включено", "Automatic switching is already on")
                              : L("Сброс к автоматическому режиму графики", "Reset to automatic graphics mode"))

                        Spacer(minLength: 8)

                        Button {
                            model.applySelectedMode()
                        } label: {
                            applyButtonLabel()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .applyDefaultShortcut(isActive)
                        .disabled(!model.canApplyMode)
                        .help(model.isModeApplied
                              ? L("Выбранный режим уже действует", "This mode is already active")
                              : L("Потребуется пароль администратора", "May require an administrator password"))
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.isBusy)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.isModeApplied)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: windowWidth, height: formHeight)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.selectedMode)
    }

    // MARK: Строка видеокарты

    private func gpuRow(_ device: GpuDeviceInfo, stats: GpuAccelStats?) -> some View {
        let known = stats != nil
        let active = stats.map { !$0.powered_off } ?? false
        let statusText: String
        if !known {
            statusText = "—"
        } else if !active {
            statusText = L("Выключена", "Off")
        } else if let util = stats?.utilization_pct {
            statusText = L("Активна · \(util) %", "Active · \(util) %")
        } else {
            statusText = L("Активна", "Active")
        }

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(device.subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                Circle()
                    .fill(active ? Color(nsColor: .systemGreen) : Color(nsColor: .tertiaryLabelColor))
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("\(device.name): \(statusText)"))
        }
    }

    // MARK: Показатели мониторинга

    private func metrics(_ st: GpuStatus) -> [SwiftUIMetricValue] {
        let amd = st.stat(for: "amd")
        let active = amd.map { !$0.powered_off } ?? false
        var items: [SwiftUIMetricValue] = []

        let mhz = L("МГц", "MHz")
        let watt = L("Вт", "W")
        let rpm = L("об/мин", "rpm")

        // Загрузка
        let loadTitle = L("Загрузка", "Load")
        if active, let util = amd?.utilization_pct {
            items.append(SwiftUIMetricValue(id: "util", title: loadTitle, value: "\(util)", unit: "%", available: true))
        } else {
            items.append(SwiftUIMetricValue(id: "util", title: loadTitle, value: "—", unit: "", available: false))
        }

        // Частота ядра
        let coreTitle = L("Частота ядра", "Core clock")
        if active, let clock = amd?.core_clock_mhz {
            items.append(SwiftUIMetricValue(id: "core", title: coreTitle, value: "\(clock)", unit: mhz, available: true))
        } else {
            items.append(SwiftUIMetricValue(id: "core", title: coreTitle, value: "—", unit: "", available: false))
        }

        // Частота памяти
        let memTitle = L("Частота памяти", "Memory clock")
        if active, let clock = amd?.memory_clock_mhz {
            items.append(SwiftUIMetricValue(id: "mem", title: memTitle, value: "\(clock)", unit: mhz, available: true))
        } else {
            items.append(SwiftUIMetricValue(id: "mem", title: memTitle, value: "—", unit: "", available: false))
        }

        // Потребление
        let powerTitle = L("Потребление", "Power")
        if active, let power = amd?.power_w {
            items.append(SwiftUIMetricValue(id: "power", title: powerTitle, value: "\(power)", unit: watt, available: true))
        } else {
            items.append(SwiftUIMetricValue(id: "power", title: powerTitle, value: "—", unit: "", available: false))
        }

        // Температура: драйвер дискретной видеокарты, иначе датчик SMC
        let tempTitle = L("Температура", "Temperature")
        if let temp = amd?.temperature_c {
            items.append(SwiftUIMetricValue(id: "temp", title: tempTitle, value: "\(temp)", unit: "°C", available: true))
        } else if let smcTemp = st.temps.gpu_c {
            items.append(SwiftUIMetricValue(id: "temp", title: tempTitle, value: "\(Int(smcTemp.rounded()))", unit: "°C", available: true))
        } else {
            items.append(SwiftUIMetricValue(id: "temp", title: tempTitle, value: "—", unit: "", available: false))
        }

        // Видеопамять
        let vramTitle = L("Видеопамять", "VRAM")
        if active, let used = amd?.vram_used_bytes {
            items.append(SwiftUIMetricValue(id: "vram", title: vramTitle, value: formatVramUsed(used), unit: "", available: true))
        } else {
            items.append(SwiftUIMetricValue(id: "vram", title: vramTitle, value: "—", unit: "", available: false))
        }

        // Вентиляторы (SMC)
        for fan in st.fans.sorted(by: { $0.index < $1.index }) {
            items.append(
                SwiftUIMetricValue(
                    id: "fan\(fan.index)",
                    title: L("Вентилятор \(fan.index + 1)", "Fan \(fan.index + 1)"),
                    value: "\(Int(fan.rpm.rounded()))",
                    unit: rpm,
                    available: true
                )
            )
        }

        return items
    }

    private func monitoringFooter(_ st: GpuStatus) -> String {
        guard let amd = st.stat(for: "amd") else {
            return L("Данные обновляются автоматически.", "Data updates automatically.")
        }
        if amd.powered_off {
            return L("Дискретная видеокарта сейчас выключена — частоты, загрузка, память и потребление "
                     + "появятся, когда она включится.",
                     "The discrete GPU is currently off — clocks, load, memory, and power will appear "
                     + "when it turns on.")
        }
        return L("Данные обновляются автоматически. Частоты, потребление и память показывает драйвер "
                 + "дискретной видеокарты.",
                 "Data updates automatically. Clocks, power, and memory are reported by the discrete GPU driver.")
    }

    @ViewBuilder
    private func applyButtonLabel() -> some View {
        if model.isBusy {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(L("Применяем…", "Applying…"))
            }
        } else if model.isModeApplied {
            Text(L("Применено", "Applied"))
        } else if let mode = model.selectedMode {
            Text(L("Применить: \(gpuModeShortLabel(mode))", "Apply: \(gpuModeShortLabel(mode))"))
                .lineLimit(1)
        } else {
            Text(L("Применить", "Apply"))
                .lineLimit(1)
        }
    }
}
