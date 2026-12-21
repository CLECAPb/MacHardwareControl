import SwiftUI
import AppKit

// MARK: - Нативный сегментированный переключатель

@available(macOS 13.0, *)
struct NativeSegmentedControl: NSViewRepresentable {
    let labels: [String]
    let tooltips: [String]
    let selectedIndex: Int?
    let enabled: Bool
    let onChange: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: labels,
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.segmentChanged(_:))
        )
        control.segmentStyle = .automatic
        control.controlSize = .regular
        control.selectedSegment = selectedIndex ?? -1
        control.isEnabled = enabled
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        for (index, tip) in tooltips.enumerated() where index < control.segmentCount {
            control.setToolTip(tip, forSegment: index)
        }
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.onChange = onChange
        if control.segmentCount != labels.count {
            control.segmentCount = labels.count
        }
        for (index, label) in labels.enumerated() where index < control.segmentCount {
            control.setLabel(label, forSegment: index)
            if index < tooltips.count {
                control.setToolTip(tooltips[index], forSegment: index)
            }
        }
        control.selectedSegment = selectedIndex ?? -1
        control.isEnabled = enabled
    }

    final class Coordinator: NSObject {
        var onChange: (Int) -> Void

        init(onChange: @escaping (Int) -> Void) {
            self.onChange = onChange
        }

        @objc func segmentChanged(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard index >= 0, index < sender.segmentCount else { return }
            onChange(index)
        }
    }
}

// MARK: - Плитка ядра

@available(macOS 13.0, *)
struct CoreTile: View {
    let number: Int
    let threadsPerCore: Int
    let isSelected: Bool
    let enabled: Bool
    let action: () -> Void

    @State private var hovering = false
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text(L("Ядро \(number)", "Core \(number)"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(isSelected ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                }

                HStack(spacing: 4) {
                    ForEach(0..<max(threadsPerCore, 1), id: \.self) { _ in
                        Capsule()
                            .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.14))
                            .frame(width: 16, height: 4)
                    }
                }

                Text(isSelected ? threadsText(threadsPerCore) : L("выключено", "off"))
                    .font(.footnote)
                    .foregroundStyle(isSelected ? Color.secondary : Color(nsColor: .tertiaryLabelColor))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(backgroundFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        borderColor,
                        style: StrokeStyle(
                            lineWidth: isSelected ? 1.5 : 1.0,
                            dash: isSelected ? [] : [4, 3]
                        )
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(enabled ? 1.0 : 0.55)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
        .help(isSelected ? L("Оставить \(coresText(number))", "Keep \(coresText(number))")
                         : L("Выключить это ядро", "Turn off this core"))
        .accessibilityLabel(Text(L("Ядро \(number)", "Core \(number)")))
        .accessibilityValue(Text(isSelected
            ? L("Включено, \(threadsText(threadsPerCore))", "On, \(threadsText(threadsPerCore))")
            : L("Выключено", "Off")))
        .accessibilityHint(Text(L("Оставить \(coresText(number))", "Keep \(coresText(number))")))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: hovering)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isSelected)
    }

    private var backgroundFill: Color {
        if isSelected {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.11)
        }
        return Color.primary.opacity(hovering && enabled ? 0.07 : 0.035)
    }

    private var borderColor: Color {
        if isSelected {
            return Color.accentColor
        }
        return Color.primary.opacity(hovering && enabled ? 0.20 : 0.10)
    }
}

// MARK: - Сводная плитка процессора

@available(macOS 13.0, *)
struct ProcessorSummaryTile: View {
    @ObservedObject var model: CoreModel
    @ObservedObject private var turbo = TurboModel.shared
    @ObservedObject private var cpuFreq = CPUFrequencyMonitor.shared
    @ObservedObject private var language = LanguageManager.shared

    var body: some View {
        HStack(spacing: 0) {
            metric(icon: "waveform.path.ecg",
                   title: L("Частота", "Frequency"),
                   value: cpuFreq.ghzText ?? "—",
                   tint: .accentColor)
            cellDivider
            metric(icon: "thermometer.medium",
                   title: L("Температура CPU", "CPU temperature"),
                   value: temperatureText,
                   tint: .accentColor)
            cellDivider
            metric(icon: "cpu",
                   title: L("Активные ядра", "Active cores"),
                   value: activeCoresText,
                   tint: .accentColor)
            cellDivider
            metric(icon: "bolt.fill",
                   title: "Turbo Boost",
                   value: turbo.summaryStateText,
                   tint: turbo.actualEnabled == true && !turbo.isForcedOff ? Color.orange : Color.secondary)
        }
        .padding(.vertical, 6)
    }

    private var cellDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.10))
            .frame(width: 1, height: 34)
    }

    private func metric(icon: String, title: String, value: String, tint: Color) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Text(value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }

    private var temperatureText: String {
        guard let t = turbo.cpuTempC else { return "—" }
        return String(format: "%.0f °C", t)
    }

    private var activeCoresText: String {
        guard let st = model.status else { return "—" }
        return L("\(st.active_cores) из \(st.max_cores)", "\(st.active_cores) of \(st.max_cores)")
    }
}

// MARK: - Главный экран

@available(macOS 13.0, *)
extension View {
    /// Назначает кнопке действие по Return только когда её вкладка активна,
    /// чтобы скрытые вкладки не перехватывали клавишу.
    @ViewBuilder
    func applyDefaultShortcut(_ enabled: Bool) -> some View {
        if enabled {
            self.keyboardShortcut(.defaultAction)
        } else {
            self
        }
    }
}

@available(macOS 13.0, *)
struct ContentView: View {
    @ObservedObject var model: CoreModel
    var isActive: Bool = true
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let windowWidth = AppLayout.windowWidth

    var body: some View {
        Group {
            if let st = model.status {
                if st.supported && st.max_cores > 0 {
                    mainForm(st)
                } else {
                    unsupportedView
                }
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
    }

    // MARK: Служебные состояния

    private var sectionHeight: CGFloat {
        AppLayout.coreContentHeight(maxCores: HardwareProfile.shared.maxCores)
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            Text(L("Читаем состояние процессора…", "Reading CPU state…"))
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .frame(width: windowWidth, height: sectionHeight)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var unsupportedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.secondary)
            Text(L("Отключение ядер недоступно", "Core control unavailable"))
                .font(.title3.weight(.semibold))
            Text(L("Для управления ядрами на лету нужен Intel Mac с macOS 15 или новее.",
                   "Live core control requires an Intel Mac with macOS 15 or later."))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(24)
        .frame(width: windowWidth, height: sectionHeight)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: Основная форма

    private func mainForm(_ st: CoreStatus) -> some View {
        let columnsCount = min(4, max(st.max_cores, 1))
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: columnsCount)
        let controlsEnabled = !model.isBusy && st.supported
        let applied = model.isApplied

        return Form {
            Section {
                ProcessorSummaryTile(model: model)
            }

            Section {
                LabeledContent {
                    Text(activeSummary(st))
                        .monospacedDigit()
                } label: {
                    Text(L("Сейчас активно", "Currently active"))
                }

                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(0..<st.max_cores, id: \.self) { index in
                        CoreTile(
                            number: index + 1,
                            threadsPerCore: st.threads_per_core,
                            isSelected: index < model.targetCores,
                            enabled: controlsEnabled
                        ) {
                            model.selectTarget(index + 1)
                        }
                    }
                }
                .padding(.vertical, 6)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.targetCores)
            } header: {
                Text(L("Процессор", "Processor"))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Нажмите на ядро, чтобы оставить его и все предыдущие.",
                           "Click a core to keep it and all previous cores."))
                    Text(footnoteText(st))
                }
            }

            TurboControlSection()

            Section {
                HStack(spacing: 8) {
                    Button {
                        model.resetAll()
                    } label: {
                        Label(L("Сброс", "Reset"), systemImage: "arrow.counterclockwise")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!model.canReset)
                    .help(model.isFullPower
                          ? L("Все ядра уже включены", "All cores are already on")
                          : L("Сброс: включить все \(coresText(st.max_cores))", "Reset: turn on all \(coresText(st.max_cores))"))

                    Spacer(minLength: 8)

                    Button {
                        model.apply()
                    } label: {
                        applyButtonLabel(applied: applied)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .applyDefaultShortcut(isActive)
                    .disabled(!model.canApply)
                    .help(applied ? L("Выбранный режим уже действует", "This mode is already active")
                                  : L("Применить выбранное число ядер", "Apply the selected core count"))
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: applied)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.isBusy)
            }
        }
        .formStyle(.grouped)
        .frame(width: windowWidth, height: AppLayout.coreContentHeight(maxCores: st.max_cores))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.targetCores)
    }

    @ViewBuilder
    private func applyButtonLabel(applied: Bool) -> some View {
        if model.isBusy {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(L("Применяем…", "Applying…"))
            }
        } else if applied {
            Text(L("Применено", "Applied"))
        } else {
            Text(L("Применить: \(coresText(model.targetCores)) · \(threadsText(model.targetThreads))",
                   "Apply: \(coresText(model.targetCores)) · \(threadsText(model.targetThreads))"))
                .lineLimit(1)
        }
    }
}
