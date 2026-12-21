import SwiftUI
import AppKit

@available(macOS 13.0, *)
final class ModernAppDelegate: NSObject, NSApplicationDelegate {
    private let isAutostart = CommandLine.arguments.contains("--autostart")

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Никаких системных вкладок окон: у приложения всегда одно окно.
        NSWindow.allowsAutomaticWindowTabbing = false
        if !storedShowInDock() {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isAutostart {
            // Если приложение уже запущено (например, LaunchAgent загружен при
            // включении тумблера), второй экземпляр сразу завершается.
            let bundleID = Bundle.main.bundleIdentifier ?? ""
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
            if !others.isEmpty {
                exit(0)
            }
        }

        NSApp.setActivationPolicy(storedShowInDock() ? .regular : .accessory)
        UpdateManager.shared.start()
        if isAutostart {
            // Запуск при входе в систему: окно не показываем, приложение
            // остаётся в верхней панели; открыть окно можно из меню.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                for window in NSApp.windows where window.styleMask.contains(.titled) {
                    window.orderOut(nil)
                }
            }
        } else {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // Окно можно закрыть — приложение остаётся в верхней панели и продолжает
    // управлять вентиляторами. Завершение — через меню в верхней панели или ⌘Q.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let window = sender.windows.first(where: { $0.styleMask.contains(.titled) }) {
            window.makeKeyAndOrderFront(nil)
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }
}

@available(macOS 13.0, *)
struct RootView: View {
    @ObservedObject var coreModel: CoreModel
    @ObservedObject var gpuModel: GpuModel
    @ObservedObject var fanModel: FanModel
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject private var settingsPanel = SettingsPanel.shared
    private let profile = HardwareProfile.shared
    @State private var selectedTab: Int = HardwareProfile.shared.defaultTab

    private func height(forTab tag: Int) -> CGFloat {
        switch tag {
        case 0:
            return AppLayout.coreContentHeight(maxCores: profile.maxCores)
        case 1:
            return AppLayout.gpuContentHeight
        case 2:
            return AppLayout.fanContentHeight
        default:
            return AppLayout.emptyContentHeight
        }
    }

    private var currentHeight: CGFloat {
        if profile.availableTabTags.isEmpty {
            return AppLayout.emptyContentHeight
        }
        if profile.availableTabTags.count == 1 {
            return height(forTab: profile.availableTabTags[0])
        }
        return height(forTab: selectedTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if profile.availableTabTags.isEmpty {
                    noControlsView
                } else if profile.availableTabTags.count == 1 {
                    singleTabView(profile.availableTabTags[0])
                } else {
                    TabView(selection: $selectedTab) {
                        if profile.coreTabVisible {
                            ContentView(model: coreModel, isActive: selectedTab == 0)
                                .tabItem {
                                    Label(L("Процессор", "Processor"), systemImage: "cpu")
                                }
                                .tag(0)
                        }
                        if profile.gpuTabVisible {
                            GpuView(model: gpuModel, isActive: selectedTab == 1)
                                .tabItem {
                                    Label(L("Графика", "Graphics"), systemImage: "display")
                                }
                                .tag(1)
                        }
                        if profile.fanTabVisible {
                            FanView(model: fanModel, isActive: selectedTab == 2)
                                .tabItem {
                                    Label(L("Вентиляторы", "Fans"), systemImage: "fanblades")
                                }
                                .tag(2)
                        }
                    }
                }
            }
            .frame(width: AppLayout.windowWidth, height: currentHeight)
            SupportFooterView()
        }
        .frame(width: AppLayout.windowWidth, height: currentHeight + SupportConfig.footerHeight)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    settingsPanel.isPresented = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .help(L("Настройки", "Settings"))
                .accessibilityLabel(Text(L("Настройки", "Settings")))
            }
        }
        .sheet(isPresented: $settingsPanel.isPresented) {
            SettingsView(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        }
        .onAppear {
            LaunchManager.shared.attach(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
            if !profile.availableTabTags.contains(selectedTab) {
                selectedTab = profile.defaultTab
            }
            coreModel.start()
            gpuModel.start()
            fanModel.start()
            TurboModel.shared.start(fanModel: fanModel)
            CPUFrequencyMonitor.shared.start()
        }
    }

    @ViewBuilder
    private func singleTabView(_ tag: Int) -> some View {
        switch tag {
        case 0:
            ContentView(model: coreModel, isActive: true)
        case 1:
            GpuView(model: gpuModel, isActive: true)
        case 2:
            FanView(model: fanModel, isActive: true)
        default:
            EmptyView()
        }
    }

    private var noControlsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(L("Нет доступных функций управления", "No control features available"))
                .font(.title3.weight(.semibold))
            Text(L("На этом Mac отключение ядер, переключение видеокарты и управление вентиляторами недоступны. Приложение остаётся в верхней панели для показа температур и оборотов.",
                   "Core control, GPU switching, and fan control are unavailable on this Mac. The app stays in the menu bar to show temperatures and fan speeds."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Верхняя панель (MenuBarExtra)

@available(macOS 13.0, *)
struct MenuBarLabel: View {
    @ObservedObject var fanModel: FanModel
    @ObservedObject var coreModel: CoreModel
    @ObservedObject var gpuModel: GpuModel
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject private var turbo = TurboModel.shared
    private let profile = HardwareProfile.shared
    @AppStorage(menuBarDisplayDefaultsKey) private var displayRaw = MenuBarDisplay.cpuTemp.rawValue

    private var effectiveDisplay: MenuBarDisplay {
        let requested = MenuBarDisplay(rawValue: displayRaw) ?? .cpuTemp
        if profile.isDisplayAvailable(requested) {
            return requested
        }
        return profile.availableMenuBarDisplays.first ?? .cpuTemp
    }

    var body: some View {
        let display = effectiveDisplay
        HStack(spacing: 4) {
            Image(systemName: display.iconName)
            if let text = labelText(display) {
                Text(text)
                    .monospacedDigit()
            }
        }
        .onAppear {
            LaunchManager.shared.attach(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
            fanModel.start()
            coreModel.start()
            gpuModel.start()
            TurboModel.shared.start(fanModel: fanModel)
            CPUFrequencyMonitor.shared.start()
        }
    }

    private func labelText(_ display: MenuBarDisplay) -> String? {
        switch display {
        case .cpuTemp:
            return fanModel.cpuTempCompact
        case .gpuTemp:
            return fanModel.gpuTempCompact
        case .bothTemps:
            let cpu = fanModel.cpuTempCompact
            let gpu = fanModel.gpuTempCompact
            if let cpu, let gpu {
                return "\(cpu)/\(gpu)"
            }
            return cpu ?? gpu
        case .fanRPM:
            return fanModel.maxFanRPM.map { "\($0)" }
        case .cores:
            guard let st = coreModel.status else { return nil }
            return coresText(st.active_cores)
        case .turbo:
            return turbo.menuBarText
        case .iconOnly:
            return nil
        }
    }
}

@available(macOS 13.0, *)
struct MenuBarView: View {
    @ObservedObject var coreModel: CoreModel
    @ObservedObject var gpuModel: GpuModel
    @ObservedObject var fanModel: FanModel
    @ObservedObject private var launchManager = LaunchManager.shared
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject private var turbo = TurboModel.shared
    @ObservedObject private var cpuFreq = CPUFrequencyMonitor.shared
    private let profile = HardwareProfile.shared

    @Environment(\.openWindow) private var openWindow
    @AppStorage(menuBarDisplayDefaultsKey) private var displayRaw = MenuBarDisplay.cpuTemp.rawValue

    private var displayBinding: Binding<String> {
        Binding(
            get: {
                let requested = MenuBarDisplay(rawValue: displayRaw) ?? .cpuTemp
                if profile.isDisplayAvailable(requested) {
                    return requested.rawValue
                }
                return (profile.availableMenuBarDisplays.first ?? .cpuTemp).rawValue
            },
            set: { newValue in
                if let display = MenuBarDisplay(rawValue: newValue), profile.isDisplayAvailable(display) {
                    displayRaw = newValue
                }
            }
        )
    }

    private var combinedAlert: Binding<AlertInfo?> {
        Binding(
            get: { coreModel.alertInfo ?? gpuModel.alertInfo ?? fanModel.alertInfo ?? launchManager.alertInfo ?? turbo.alertInfo },
            set: { newValue in
                if newValue == nil {
                    coreModel.alertInfo = nil
                    gpuModel.alertInfo = nil
                    fanModel.alertInfo = nil
                    launchManager.alertInfo = nil
                    turbo.alertInfo = nil
                }
            }
        )
    }

    private var coreOptions: [Int] {
        guard let st = coreModel.status, st.supported else { return [] }
        return presetCoreCounts(maxCores: max(1, st.max_cores)).sorted()
    }

    private var coresSupported: Bool {
        guard let st = coreModel.status else { return false }
        return st.supported && st.max_cores >= 1
    }

    private var gpuCommonMode: Int? {
        guard let gm = gpuModel.status?.gpu_mode, let b = gm.battery, let a = gm.ac, b == a else {
            return nil
        }
        return b
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Температуры CPU и GPU отдельно
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("CPU")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(fanModel.cpuTempText)
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                    if let freq = cpuFreq.shortText {
                        Text(freq)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("GPU")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(fanModel.gpuTempText)
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                }
            }

            Divider()

            // Количество ядер (только если Mac это поддерживает)
            if profile.coreTabVisible {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("Процессор", "Processor"))
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        if coreModel.isBusy {
                            ProgressView()
                                .controlSize(.small)
                        } else if let st = coreModel.status, st.supported {
                            Text(L("Сейчас: \(st.active_cores) из \(st.max_cores)",
                                   "Now: \(st.active_cores) of \(st.max_cores)"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    if coresSupported {
                        HStack(spacing: 6) {
                            ForEach(coreOptions, id: \.self) { count in
                                popoverButton(
                                    coresText(count),
                                    active: coreModel.status?.active_cores == count,
                                    enabled: !coreModel.isBusy,
                                    busy: coreModel.isBusy
                                ) {
                                    coreModel.applyCores(count)
                                }
                            }
                        }
                    } else {
                        Text(L("Управление ядрами недоступно", "Core control is unavailable"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if turbo.supported {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(turbo.isEnabledForUI ? Color.orange : Color.secondary)
                            Text("Turbo Boost")
                                .font(.footnote.weight(.medium))
                            Text(turbo.statusTitle)
                                .font(.footnote)
                                .foregroundStyle(turbo.isEnabledForUI ? Color.orange : Color.secondary)
                            Spacer(minLength: 8)
                            if turbo.isBusy {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Toggle("", isOn: Binding(
                                get: { turbo.isEnabledForUI },
                                set: { turbo.userSetEnabled($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(!turbo.isToggleEnabled)
                            .accessibilityLabel(Text("Turbo Boost"))
                        }
                        .help(turbo.speedAndTempText)
                    }
                }

                Divider()
            }

            // Режим видеокарты (только на Mac с дискретной видеокартой)
            if profile.gpuTabVisible && gpuModel.modeSupported {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("Режим видеокарты", "GPU mode"))
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        if gpuModel.isBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    HStack(spacing: 6) {
                        popoverButton(
                            L("Авто", "Auto"),
                            active: gpuCommonMode == 2,
                            enabled: !gpuModel.isBusy,
                            busy: gpuModel.isBusy
                        ) {
                            gpuModel.chooseMode(2)
                        }
                        popoverButton(
                            L("Встроенная", "Integrated"),
                            active: gpuCommonMode == 0,
                            enabled: !gpuModel.isBusy,
                            busy: gpuModel.isBusy
                        ) {
                            gpuModel.chooseMode(0)
                        }
                        popoverButton(
                            L("Дискретная", "Discrete"),
                            active: gpuCommonMode == 1,
                            enabled: !gpuModel.isBusy,
                            busy: gpuModel.isBusy
                        ) {
                            gpuModel.chooseMode(1)
                        }
                    }
                }

                Divider()
            }

            // Режим вентиляторов (только если есть управляемые вентиляторы)
            if profile.fanTabVisible {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("Режим вентиляторов", "Fan mode"))
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        if fanModel.isBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    HStack(spacing: 6) {
                        popoverButton(
                            L("Авто", "Auto"),
                            active: fanModel.mode == .auto,
                            enabled: fanModel.status != nil,
                            busy: fanModel.isBusy
                        ) {
                            fanModel.enableAuto()
                        }
                        popoverButton(
                            L("Ручной", "Manual"),
                            active: fanModel.mode == .curve,
                            enabled: fanModel.status != nil && !fanModel.fans.isEmpty,
                            busy: fanModel.isBusy
                        ) {
                            fanModel.applyCurve()
                        }
                        popoverButton(
                            L("Максимум", "Maximum"),
                            active: fanModel.mode == .max,
                            enabled: fanModel.status != nil,
                            busy: fanModel.isBusy
                        ) {
                            fanModel.enableMax()
                        }
                    }
                }

                Divider()
            }

            // Что показывать в верхней панели при закрытой менюшке
            HStack(spacing: 8) {
                Text(L("В строке меню", "Menu bar"))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Picker("", selection: displayBinding) {
                    ForEach(profile.availableMenuBarDisplays) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 190)
            }

            Divider()

            HStack(spacing: 8) {
                Button(L("Открыть Hardware Control…", "Open Hardware Control…")) {
                    bringMainWindowToFront()
                }
                Spacer(minLength: 8)
                Button {
                    bringMainWindowToFront()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        SettingsPanel.shared.isPresented = true
                    }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .regular))
                }
                .buttonStyle(.borderless)
                .help(L("Настройки", "Settings"))
                .accessibilityLabel(Text(L("Настройки", "Settings")))
                Button(L("Завершить", "Quit")) {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 360)
        .alert(item: combinedAlert) { info in
            Alert(
                title: Text(info.title),
                message: Text(info.message),
                dismissButton: .default(Text(L("Понятно", "OK")))
            )
        }
        .onAppear {
            LaunchManager.shared.attach(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
            coreModel.start()
            gpuModel.start()
            fanModel.start()
        }
    }

    private func bringMainWindowToFront() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
        // Единственное окно: если оно уже открыто (или скрыто после
        // автозапуска) — выводим его на передний план.
        DispatchQueue.main.async {
            if let window = NSApp.windows.first(where: { $0.styleMask.contains(.titled) }) {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    @ViewBuilder
    private func popoverButton(_ title: String,
                               active: Bool,
                               enabled: Bool,
                               busy: Bool,
                               action: @escaping () -> Void) -> some View {
        if active {
            Button(action: action) {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(busy)
        } else {
            Button(action: action) {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(!enabled || busy)
        }
    }
}

@available(macOS 13.0, *)
struct ModernSwiftUIApp: App {
    @NSApplicationDelegateAdaptor(ModernAppDelegate.self) private var appDelegate
    @StateObject private var coreModel = CoreModel()
    @StateObject private var gpuModel = GpuModel()
    @StateObject private var fanModel = FanModel()

    var body: some Scene {
        Window("Hardware Control", id: "main") {
            RootView(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarView(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        } label: {
            MenuBarLabel(fanModel: fanModel, coreModel: coreModel, gpuModel: gpuModel)
        }
        .menuBarExtraStyle(.window)
    }
}
