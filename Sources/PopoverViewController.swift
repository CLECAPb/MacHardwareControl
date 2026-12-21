import AppKit
import Combine
import Foundation

@MainActor
final class PopoverViewController: NSViewController {
    let coreModel: CoreModel
    let gpuModel: GpuModel
    let fanModel: FanModel
    let profile = HardwareProfile.shared
    private let launchManager = LaunchManager.shared
    private var cancellables = Set<AnyCancellable>()
    private var lastSignature = ""
    private var popup: NSPopUpButton?
    var onOpen: (() -> Void)?
    var onSettings: (() -> Void)?
    var onQuit: (() -> Void)?
    var onSizeChanged: ((NSSize) -> Void)?

    init(coreModel: CoreModel, gpuModel: GpuModel, fanModel: FanModel) {
        self.coreModel = coreModel
        self.gpuModel = gpuModel
        self.fanModel = fanModel
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 300))
        root.wantsLayer = true
        root.layer?.backgroundColor = UITheme.pageBackground.cgColor
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        for pub in [coreModel.objectWillChange.eraseToAnyPublisher(),
                    gpuModel.objectWillChange.eraseToAnyPublisher(),
                    fanModel.objectWillChange.eraseToAnyPublisher(),
                    TurboModel.shared.objectWillChange.eraseToAnyPublisher(),
                    CPUFrequencyMonitor.shared.objectWillChange.eraseToAnyPublisher(),
                    launchManager.objectWillChange.eraseToAnyPublisher(),
                    LanguageManager.shared.objectWillChange.eraseToAnyPublisher()] {
            pub.sink { [weak self] _ in
                DispatchQueue.main.async { self?.refresh() }
            }
            .store(in: &cancellables)
        }
        refresh(force: true)
    }

    private func currentDisplayRaw() -> String {
        let requested = MenuBarDisplay(rawValue: UserDefaults.standard.string(forKey: menuBarDisplayDefaultsKey) ?? "") ?? .cpuTemp
        if profile.isDisplayAvailable(requested) { return requested.rawValue }
        return (profile.availableMenuBarDisplays.first ?? .cpuTemp).rawValue
    }

    private func refresh(force: Bool = false) {
        let lang = LanguageManager.shared.isEnglish ? "en" : "ru"
        let gm = gpuModel.status?.gpu_mode
        let sig = [
            fanModel.cpuTempText, fanModel.gpuTempText,
            coreModel.status.map { "\($0.active_cores)/\($0.max_cores)/\($0.supported)" } ?? "nil",
            "\(coreModel.isBusy)", "\(coreModel.targetCores)",
            "\(gpuModel.modeSupported)", "\(gm?.battery ?? -1)/\(gm?.ac ?? -1)", "\(gpuModel.isBusy)",
            "\(fanModel.status != nil)", fanModel.mode.rawValue, "\(fanModel.isBusy)",
            "\(fanModel.fans.isEmpty)", "\(launchManager.isBusy)", currentDisplayRaw(), lang,
            TurboModel.shared.statusTitle, "\(TurboModel.shared.isEnabledForUI)",
            "\(TurboModel.shared.isBusy)", "\(TurboModel.shared.isToggleEnabled)",
            "\(TurboModel.shared.supported)", CPUFrequencyMonitor.shared.shortText ?? "-",
        ].joined(separator: "|")
        if !force && sig == lastSignature { return }
        lastSignature = sig
        rebuild()
    }

    private func divider() -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let line = SeparatorLine()
        wrap.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            line.topAnchor.constraint(equalTo: wrap.topAnchor),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    private func sectionTitle(_ text: String, busy: Bool) -> NSStackView {
        let row = makeStack(.horizontal, spacing: 6, alignment: .centerY)
        row.addArrangedSubview(makeLabel(text, font: UITheme.font(12.5, .semibold)))
        row.addArrangedSubview(makeSpacer())
        if busy {
            let p = makeProgressIndicator()
            p.startAnimation(nil)
            row.addArrangedSubview(p)
        }
        return row
    }

    private func makePillRow(_ buttons: [(String, Bool, Bool, () -> Void)]) -> NSStackView {
        let row = makeStack(.horizontal, spacing: 6, alignment: .centerY)
        row.distribution = .fillEqually
        for (title, active, enabled, action) in buttons {
            let b = PillButton(title: title, target: self, action: #selector(pillTapped(_:)))
            b.isActive = active
            b.isEnabled = enabled
            b.isDimmed = false
            b.heightAnchor.constraint(equalToConstant: 26).isActive = true
            pillActions[ObjectIdentifier(b)] = action
            row.addArrangedSubview(b)
        }
        return row
    }

    private var pillActions: [ObjectIdentifier: () -> Void] = [:]

    @objc private func pillTapped(_ sender: NSButton) {
        if let action = pillActions[ObjectIdentifier(sender)] {
            action()
        }
    }

    private func rebuild() {
        pillActions.removeAll()
        view.subviews.forEach { $0.removeFromSuperview() }
        view.layer?.backgroundColor = UITheme.pageBackground.cgColor
        let stack = makeStack(.vertical, spacing: 9)
        pinToEdges(stack, in: view, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))

        // Температуры CPU и GPU
        let temps = makeStack(.horizontal, spacing: 12, alignment: .top)
        let cpuCol = makeStack(.vertical, spacing: 1, alignment: .leading)
        cpuCol.addArrangedSubview(makeLabel("CPU", font: UITheme.font(11, .medium), color: UITheme.secondaryText))
        cpuCol.addArrangedSubview(makeLabel(fanModel.cpuTempText, font: UITheme.monoFont(20, .semibold)))
        if let freq = CPUFrequencyMonitor.shared.shortText {
            cpuCol.addArrangedSubview(makeLabel(freq, font: UITheme.monoFont(11), color: UITheme.secondaryText))
        }
        let gpuCol = makeStack(.vertical, spacing: 1, alignment: .trailing)
        gpuCol.addArrangedSubview(makeLabel("GPU", font: UITheme.font(11, .medium), color: UITheme.secondaryText))
        gpuCol.addArrangedSubview(makeLabel(fanModel.gpuTempText, font: UITheme.monoFont(20, .semibold), alignment: .right))
        temps.addArrangedSubview(cpuCol)
        temps.addArrangedSubview(makeSpacer())
        temps.addArrangedSubview(gpuCol)
        stack.addArrangedSubview(temps)
        stack.addArrangedSubview(divider())

        // Ядра
        if profile.coreTabVisible {
            let coreRow = sectionTitle(L("Процессор", "Processor"), busy: coreModel.isBusy)
            if let st = coreModel.status, st.supported {
                let now = makeLabel(L("Сейчас: \(st.active_cores) из \(st.max_cores)",
                                      "Now: \(st.active_cores) of \(st.max_cores)"),
                                    font: UITheme.monoFont(11), color: UITheme.secondaryText, alignment: .right)
                coreRow.addArrangedSubview(now)
            }
            stack.addArrangedSubview(coreRow)
            if let st = coreModel.status, st.supported && st.max_cores >= 1 {
                let options = presetCoreCounts(maxCores: max(1, st.max_cores)).sorted()
                let buttons: [(String, Bool, Bool, () -> Void)] = options.map { count in
                    (coresText(count), st.active_cores == count, !coreModel.isBusy, { [weak self] in
                        self?.coreModel.applyCores(count)
                    })
                }
                stack.addArrangedSubview(makePillRow(buttons))
            } else {
                stack.addArrangedSubview(makeLabel(L("Управление ядрами недоступно", "Core control is unavailable"),
                                                   font: UITheme.font(11), color: UITheme.secondaryText))
            }
            let turbo = TurboModel.shared
            if turbo.supported {
                let turboRow = makeStack(.horizontal, spacing: 6, alignment: .centerY)
                turboRow.addArrangedSubview(makeLabel("Turbo Boost", font: UITheme.font(11.5, .medium)))
                turboRow.addArrangedSubview(makeLabel(turbo.statusTitle, font: UITheme.font(11),
                                                      color: turbo.isEnabledForUI ? .systemOrange : UITheme.secondaryText))
                turboRow.addArrangedSubview(makeSpacer())
                if turbo.isBusy {
                    let p = makeProgressIndicator()
                    p.startAnimation(nil)
                    turboRow.addArrangedSubview(p)
                }
                let sw = NSSwitch()
                sw.state = turbo.isEnabledForUI ? .on : .off
                sw.target = self
                sw.action = #selector(turboSwitchChanged(_:))
                sw.isEnabled = turbo.isToggleEnabled
                sw.toolTip = turbo.speedAndTempText
                turboRow.addArrangedSubview(sw)
                stack.addArrangedSubview(turboRow)
            }
            stack.addArrangedSubview(divider())
        }

        // Режим видеокарты
        if profile.gpuTabVisible && gpuModel.modeSupported {
            stack.addArrangedSubview(sectionTitle(L("Режим видеокарты", "GPU mode"), busy: gpuModel.isBusy))
            let gm = gpuModel.status?.gpu_mode
            let common: Int? = (gm?.battery != nil && gm?.battery == gm?.ac) ? gm?.battery : nil
            let busy = gpuModel.isBusy
            stack.addArrangedSubview(makePillRow([
                (L("Авто", "Auto"), common == 2, !busy, { [weak self] in self?.gpuModel.chooseMode(2) }),
                (L("Встроенная", "Integrated"), common == 0, !busy, { [weak self] in self?.gpuModel.chooseMode(0) }),
                (L("Дискретная", "Discrete"), common == 1, !busy, { [weak self] in self?.gpuModel.chooseMode(1) }),
            ]))
            stack.addArrangedSubview(divider())
        }

        // Режим вентиляторов
        if profile.fanTabVisible {
            stack.addArrangedSubview(sectionTitle(L("Режим вентиляторов", "Fan mode"), busy: fanModel.isBusy))
            let hasStatus = fanModel.status != nil
            stack.addArrangedSubview(makePillRow([
                (L("Авто", "Auto"), fanModel.mode == .auto, hasStatus,
                 { [weak self] in self?.fanModel.enableAuto() }),
                (L("Ручной", "Manual"), fanModel.mode == .curve, hasStatus && !fanModel.fans.isEmpty,
                 { [weak self] in self?.fanModel.applyCurve() }),
                (L("Максимум", "Maximum"), fanModel.mode == .max, hasStatus,
                 { [weak self] in self?.fanModel.enableMax() }),
            ]))
            stack.addArrangedSubview(divider())
        }

        // Что показывать в строке меню
        let menuRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        menuRow.addArrangedSubview(makeLabel(L("В строке меню", "Menu bar"), font: UITheme.font(12.5, .semibold)))
        menuRow.addArrangedSubview(makeSpacer())
        let pop = NSPopUpButton(frame: .zero, pullsDown: false)
        pop.translatesAutoresizingMaskIntoConstraints = false
        pop.widthAnchor.constraint(equalToConstant: 190).isActive = true
        for option in profile.availableMenuBarDisplays {
            pop.addItem(withTitle: option.title)
            pop.lastItem?.representedObject = option.rawValue
        }
        let raw = currentDisplayRaw()
        if let idx = pop.itemArray.firstIndex(where: { ($0.representedObject as? String) == raw }) {
            pop.selectItem(at: idx)
        }
        pop.target = self
        pop.action = #selector(menuBarDisplayChanged(_:))
        popup = pop
        menuRow.addArrangedSubview(pop)
        stack.addArrangedSubview(menuRow)
        stack.addArrangedSubview(divider())

        // Нижняя строка
        let bottom = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        let openButton = NSButton(title: L("Открыть Hardware Control…", "Open Hardware Control…"),
                                  target: self, action: #selector(openTapped))
        openButton.bezelStyle = .rounded
        openButton.font = UITheme.font(12.5)
        openButton.translatesAutoresizingMaskIntoConstraints = false
        bottom.addArrangedSubview(openButton)
        bottom.addArrangedSubview(makeSpacer())
        let gear = makeGearButton(target: self, action: #selector(settingsTapped))
        bottom.addArrangedSubview(gear)
        let quitButton = NSButton(title: L("Завершить", "Quit"), target: self, action: #selector(quitTapped))
        quitButton.isBordered = false
        quitButton.font = UITheme.font(12.5)
        quitButton.contentTintColor = UITheme.secondaryText
        quitButton.translatesAutoresizingMaskIntoConstraints = false
        bottom.addArrangedSubview(quitButton)
        stack.addArrangedSubview(bottom)

        // Все строки popover — на всю ширину (кнопки распределяются равномерно).
        for v in stack.arrangedSubviews {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        view.layoutSubtreeIfNeeded()
        let fit = stack.fittingSize
        let size = NSSize(width: 360, height: fit.height + 28)
        preferredContentSize = size
        onSizeChanged?(size)
    }

    func prepareToShow() {
        refresh(force: true)
    }

    @objc private func turboSwitchChanged(_ sender: NSSwitch) {
        TurboModel.shared.userSetEnabled(sender.state == .on)
    }

    @objc private func menuBarDisplayChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: menuBarDisplayDefaultsKey)
        NotificationCenter.default.post(name: .menuBarDisplayChanged, object: nil)
    }

    @objc private func openTapped() { onOpen?() }
    @objc private func settingsTapped() { onSettings?() }
    @objc private func quitTapped() { onQuit?() }
}

extension Notification.Name {
    static let menuBarDisplayChanged = Notification.Name("HardwareControl.menuBarDisplayChanged")
}
