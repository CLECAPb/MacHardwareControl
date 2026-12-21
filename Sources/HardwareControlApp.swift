import AppKit
import Combine
import Foundation

@main
struct HardwareControlMain {
    static func main() {
        if #available(macOS 13.0, *) {
            // Современный интерфейс SwiftUI (Ventura и новее, включая Sequoia).
            ModernSwiftUIApp.main()
        } else {
            // Совместимый интерфейс AppKit для macOS Catalina (10.15) и Monterey.
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(storedShowInDock() ? .regular : .accessory)
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let isAutostart = CommandLine.arguments.contains("--autostart")
    private let profile = HardwareProfile.shared
    let coreModel = CoreModel()
    let gpuModel = GpuModel()
    let fanModel = FanModel()
    private let launchManager = LaunchManager.shared

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var popoverVC: PopoverViewController?
    private var mainWindowController: MainWindowController?
    private var settingsController: SettingsWindowController?
    private var cancellables = Set<AnyCancellable>()

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isAutostart {
            let bundleID = Bundle.main.bundleIdentifier ?? ""
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
            if !others.isEmpty {
                exit(0)
            }
        }

        setupMainMenu()
        UpdateManager.shared.start()
        launchManager.attach(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        if profile.coreTabVisible {
            coreModel.start()
        }
        if profile.gpuTabVisible {
            gpuModel.start()
        }
        fanModel.start()
        TurboModel.shared.start(fanModel: fanModel)
        CPUFrequencyMonitor.shared.start()

        setupStatusItem()
        observeChanges()

        if !isAutostart {
            showMainWindow()
        }
    }

    // MARK: Меню приложения

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("Завершить Hardware Control", "Quit Hardware Control"),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    // MARK: Строка меню

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp])
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
            button.font = UITheme.monoFont(13)
        }
        statusItem = item

        let vc = PopoverViewController(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        vc.onOpen = { [weak self] in self?.showMainWindow() }
        vc.onSettings = { [weak self] in self?.showSettings() }
        vc.onQuit = { NSApp.terminate(nil) }
        vc.onSizeChanged = { [weak self] size in
            self?.popover?.contentSize = size
        }
        popoverVC = vc

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = vc
        _ = vc.view
        pop.contentSize = vc.preferredContentSize
        popover = pop
        refreshStatusItem()
    }

    private func effectiveDisplay() -> MenuBarDisplay {
        let requested = MenuBarDisplay(rawValue: UserDefaults.standard.string(forKey: menuBarDisplayDefaultsKey) ?? "") ?? .cpuTemp
        if profile.isDisplayAvailable(requested) { return requested }
        return profile.availableMenuBarDisplays.first ?? .cpuTemp
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let display = effectiveDisplay()
        button.image = StatusIcon.image(for: display)
        button.title = statusText(for: display) ?? ""
        button.toolTip = "Hardware Control"
    }

    private func statusText(for display: MenuBarDisplay) -> String? {
        switch display {
        case .cpuTemp:
            return fanModel.cpuTempCompact
        case .gpuTemp:
            return fanModel.gpuTempCompact
        case .bothTemps:
            let cpu = fanModel.cpuTempCompact
            let gpu = fanModel.gpuTempCompact
            if let cpu, let gpu { return "\(cpu)/\(gpu)" }
            return cpu ?? gpu
        case .fanRPM:
            return fanModel.maxFanRPM.map { "\($0)" }
        case .cores:
            guard let st = coreModel.status else { return nil }
            return coresText(st.active_cores)
        case .turbo:
            return TurboModel.shared.menuBarText
        case .iconOnly:
            return nil
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popoverVC?.prepareToShow()
            popover.contentSize = popoverVC?.preferredContentSize ?? popover.contentSize
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    // MARK: Наблюдение за моделями

    private func observeChanges() {
        let pubs: [AnyPublisher<Void, Never>] = [
            fanModel.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            coreModel.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            gpuModel.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            TurboModel.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            LanguageManager.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        for pub in pubs {
            pub.sink { [weak self] _ in
                DispatchQueue.main.async { self?.refreshStatusItem() }
            }
            .store(in: &cancellables)
        }
        NotificationCenter.default.addObserver(forName: .menuBarDisplayChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshStatusItem() }
        }

        coreModel.$alertInfo.sink { [weak self] info in
            guard let info else { return }
            DispatchQueue.main.async {
                self?.showAlert(info) { self?.coreModel.alertInfo = nil }
            }
        }.store(in: &cancellables)
        gpuModel.$alertInfo.sink { [weak self] info in
            guard let info else { return }
            DispatchQueue.main.async {
                self?.showAlert(info) { self?.gpuModel.alertInfo = nil }
            }
        }.store(in: &cancellables)
        fanModel.$alertInfo.sink { [weak self] info in
            guard let info else { return }
            DispatchQueue.main.async {
                self?.showAlert(info) { self?.fanModel.alertInfo = nil }
            }
        }.store(in: &cancellables)
        TurboModel.shared.$alertInfo.sink { [weak self] info in
            guard let info else { return }
            DispatchQueue.main.async {
                self?.showAlert(info) { TurboModel.shared.alertInfo = nil }
            }
        }.store(in: &cancellables)
        launchManager.$alertInfo.sink { [weak self] info in
            guard let info else { return }
            DispatchQueue.main.async {
                self?.showAlert(info) { self?.launchManager.alertInfo = nil }
            }
        }.store(in: &cancellables)
    }

    private var alertVisible = false

    private func showAlert(_ info: AlertInfo, clear: @escaping () -> Void) {
        guard !alertVisible else {
            clear()
            return
        }
        alertVisible = true
        let alert = NSAlert()
        alert.messageText = info.title
        alert.informativeText = info.message
        alert.addButton(withTitle: L("Понятно", "OK"))
        alert.runModal()
        alertVisible = false
        clear()
    }

    // MARK: Окна

    func showMainWindow() {
        popover?.performClose(nil)
        if mainWindowController == nil {
            let controller = MainWindowController(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
            controller.setSettingsHandler { [weak self] in self?.showSettings() }
            mainWindowController = controller
        }
        guard let window = mainWindowController?.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showSettings() {
        popover?.performClose(nil)
        if settingsController == nil {
            settingsController = SettingsWindowController(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        }
        settingsController?.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }
}
