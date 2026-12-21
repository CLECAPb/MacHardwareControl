import AppKit
import Combine

@MainActor
final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Окно настройки автоматизации Turbo Boost для AppKit-интерфейса (macOS 10.15–12).
@MainActor
final class TurboAutomationWindowController: NSWindowController {
    private let turbo = TurboModel.shared
    private let launchManager = LaunchManager.shared
    private var cancellables = Set<AnyCancellable>()

    private var checkboxes: [String: NSButton] = [:]
    private var batteryStepper: NSStepper?
    private var tempStepper: NSStepper?
    private var fanStepper: NSStepper?
    private var batteryValueLabel: NSTextField?
    private var tempValueLabel: NSTextField?
    private var fanValueLabel: NSTextField?
    private var infoLabel: NSTextField?
    private var powerLabel: NSTextField?
    private var noteLabel: NSTextField?
    private var rulesStack: NSStackView?
    private var lastRulesSignature = ""

    private let contentWidth: CGFloat = 500

    init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
                           styleMask: [.titled, .closable],
                           backing: .buffered,
                           defer: false)
        win.title = L("Автоматизация Turbo Boost", "Turbo Boost automation")
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        buildUI()
        syncFromModel(forceRules: true)
        turbo.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.syncFromModel(forceRules: false) } }
            .store(in: &cancellables)
        launchManager.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.syncFromModel(forceRules: false) } }
            .store(in: &cancellables)
        LanguageManager.shared.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildAll() } }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Построение интерфейса

    private func buildUI() {
        guard let window else { return }
        let root = NSView()
        window.contentView = root

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        root.addSubview(scroll)

        let doc = FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        let stack = makeStack(.vertical, spacing: 12, alignment: .leading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -58),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        // Сводка
        let info = makeLabel("", font: UITheme.font(13.5, .semibold))
        infoLabel = info
        stack.addArrangedSubview(info)
        let power = makeLabel("", font: UITheme.font(11.5), color: UITheme.secondaryText)
        powerLabel = power
        stack.addArrangedSubview(power)
        let note = makeLabel("", font: UITheme.font(11.5), color: .systemOrange, wraps: true)
        noteLabel = note
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true

        // Запуск и вход в систему
        stack.addArrangedSubview(sectionTitle(L("Запуск и вход в систему", "Launch & login")))
        let launchCard = makeCard(stack: stack)
        launchCard.addArrangedSubview(makeCheckbox(L("Применять выбранное состояние при запуске",
                                                    "Apply the selected state on launch"),
                                                   key: "applyOnLaunch", action: #selector(checkboxChanged(_:))))
        let launchNote = makeLabel(L("В том числе после выхода из сна и перезапуска приложения. Автозапуск при входе в систему настраивается в разделе «Общие» настроек.",
                                     "Including after sleep and app relaunch. Launch at login is configured in General settings."),
                                   font: UITheme.font(11), color: UITheme.secondaryText, wraps: true)
        launchNote.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
        launchCard.addArrangedSubview(launchNote)

        // Питание
        stack.addArrangedSubview(sectionTitle(L("Питание", "Power")))
        let powerCard = makeCard(stack: stack)
        powerCard.addArrangedSubview(makeCheckbox(L("Отключать при работе от батареи",
                                                    "Disable when running on battery"),
                                                  key: "disableOnBattery", action: #selector(checkboxChanged(_:))))
        let lowRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        lowRow.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
        let lowCheck = makeCheckbox(L("Отключать при заряде ниже", "Disable when battery is below"),
                                    key: "lowBatteryEnabled", action: #selector(checkboxChanged(_:)))
        lowRow.addArrangedSubview(lowCheck)
        lowRow.addArrangedSubview(makeSpacer())
        let lowValue = makeLabel("20 %", font: UITheme.monoFont(12), color: UITheme.secondaryText, alignment: .right)
        lowValue.widthAnchor.constraint(equalToConstant: 52).isActive = true
        batteryValueLabel = lowValue
        lowRow.addArrangedSubview(lowValue)
        let lowStepper = NSStepper()
        lowStepper.minValue = 5
        lowStepper.maxValue = 95
        lowStepper.increment = 5
        lowStepper.valueWraps = false
        lowStepper.tag = 1
        lowStepper.target = self
        lowStepper.action = #selector(stepperChanged(_:))
        lowStepper.translatesAutoresizingMaskIntoConstraints = false
        lowStepper.widthAnchor.constraint(equalToConstant: 20).isActive = true
        batteryStepper = lowStepper
        lowRow.addArrangedSubview(lowStepper)
        powerCard.addArrangedSubview(lowRow)

        // Температура и вентиляторы
        stack.addArrangedSubview(sectionTitle(L("Температура и вентиляторы", "Temperature & fans")))
        let thermalCard = makeCard(stack: stack)
        let tempRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        tempRow.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
        tempRow.addArrangedSubview(makeCheckbox(L("Отключать при температуре CPU выше",
                                                  "Disable when CPU temperature is above"),
                                                key: "highTempEnabled", action: #selector(checkboxChanged(_:))))
        tempRow.addArrangedSubview(makeSpacer())
        let tempValue = makeLabel("90 °C", font: UITheme.monoFont(12), color: UITheme.secondaryText, alignment: .right)
        tempValue.widthAnchor.constraint(equalToConstant: 52).isActive = true
        tempValueLabel = tempValue
        tempRow.addArrangedSubview(tempValue)
        let tStep = NSStepper()
        tStep.minValue = 50
        tStep.maxValue = 100
        tStep.increment = 5
        tStep.tag = 2
        tStep.target = self
        tStep.action = #selector(stepperChanged(_:))
        tStep.translatesAutoresizingMaskIntoConstraints = false
        tStep.widthAnchor.constraint(equalToConstant: 20).isActive = true
        tempStepper = tStep
        tempRow.addArrangedSubview(tStep)
        thermalCard.addArrangedSubview(tempRow)

        let fanRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        fanRow.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
        fanRow.addArrangedSubview(makeCheckbox(L("Отключать при оборотах вентиляторов выше",
                                                 "Disable when fan speed is above"),
                                               key: "highFanEnabled", action: #selector(checkboxChanged(_:))))
        fanRow.addArrangedSubview(makeSpacer())
        let fanValue = makeLabel("4500", font: UITheme.monoFont(12), color: UITheme.secondaryText, alignment: .right)
        fanValue.widthAnchor.constraint(equalToConstant: 52).isActive = true
        fanValueLabel = fanValue
        fanRow.addArrangedSubview(fanValue)
        let fStep = NSStepper()
        fStep.minValue = 2000
        fStep.maxValue = 6500
        fStep.increment = 100
        fStep.tag = 3
        fStep.target = self
        fStep.action = #selector(stepperChanged(_:))
        fStep.translatesAutoresizingMaskIntoConstraints = false
        fStep.widthAnchor.constraint(equalToConstant: 20).isActive = true
        fanStepper = fStep
        fanRow.addArrangedSubview(fStep)
        thermalCard.addArrangedSubview(fanRow)

        // Приложения
        stack.addArrangedSubview(sectionTitle(L("Приложения", "Applications")))
        let appsCard = makeCard(stack: stack)
        let rules = makeStack(.vertical, spacing: 6, alignment: .leading)
        rulesStack = rules
        appsCard.addArrangedSubview(rules)
        let appsNote = makeLabel(L("Правило срабатывает в момент запуска выбранного приложения, пока Hardware Control открыт.",
                                   "The rule triggers when the selected application launches while Hardware Control is running."),
                                 font: UITheme.font(11), color: UITheme.secondaryText, wraps: true)
        appsNote.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
        appsCard.addArrangedSubview(appsNote)
        let addButton = makeBorderedButton(L("Добавить приложение…", "Add application…"),
                                           target: self, action: #selector(addAppTapped))
        addButton.controlSize = .small
        appsCard.addArrangedSubview(addButton)

        // Нижняя панель с кнопкой «Готово»
        let done = makeProminentButton(L("Готово", "Done"), target: self, action: #selector(doneTapped))
        done.keyEquivalent = "\r"
        root.addSubview(done)
        NSLayoutConstraint.activate([
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])
    }

    private func rebuildAll() {
        window?.contentView?.subviews.forEach { $0.removeFromSuperview() }
        checkboxes.removeAll()
        rulesStack = nil
        lastRulesSignature = ""
        buildUI()
        syncFromModel(forceRules: true)
    }

    private func sectionTitle(_ text: String) -> NSTextField {
        makeLabel(text, font: UITheme.font(13, .semibold))
    }

    /// Создаёт карточку, добавляет её в stack и возвращает внутренний вертикальный стек.
    private func makeCard(stack: NSStackView) -> NSStackView {
        let card = CardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        stack.addArrangedSubview(card)
        let inner = makeStack(.vertical, spacing: 8, alignment: .leading)
        pinToEdges(inner, in: card, insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
        return inner
    }

    private func makeCheckbox(_ title: String, key: String, action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: action)
        b.identifier = NSUserInterfaceItemIdentifier(key)
        b.font = UITheme.font(13)
        b.translatesAutoresizingMaskIntoConstraints = false
        checkboxes[key] = b
        return b
    }

    // MARK: - Синхронизация

    private func syncFromModel(forceRules: Bool) {
        let lm = launchManager
        let noteText: String
        if lm.accessMode != .helper {
            noteText = L("Автоматические правила работают без пароля только в режиме «Дать доступ программе» в настройках. Сейчас правила сохраняются, но не применяются автоматически.",
                         "Automatic rules work without a password only in “Grant access to the app” mode. Rules are saved now but are not applied automatically.")
        } else {
            noteText = ""
        }
        noteLabel?.stringValue = noteText
        noteLabel?.isHidden = noteText.isEmpty

        infoLabel?.stringValue = turbo.statusTitle + " · " + turbo.speedAndTempText
        let powerParts: [String] = [turbo.onBattery ? L("от батареи", "on battery") : L("от сети", "plugged in"),
                                    turbo.batteryPercent.map { "\($0) %" } ?? ""].filter { !$0.isEmpty }
        powerLabel?.stringValue = L("Питание: ", "Power: ") + powerParts.joined(separator: " · ")

        checkboxes["applyOnLaunch"]?.state = turbo.applyOnLaunch ? .on : .off
        checkboxes["disableOnBattery"]?.state = turbo.disableOnBattery ? .on : .off
        checkboxes["lowBatteryEnabled"]?.state = turbo.lowBatteryEnabled ? .on : .off
        checkboxes["highTempEnabled"]?.state = turbo.highTempEnabled ? .on : .off
        checkboxes["highFanEnabled"]?.state = turbo.highFanEnabled ? .on : .off

        batteryStepper?.integerValue = turbo.lowBatteryThreshold
        batteryStepper?.isEnabled = turbo.lowBatteryEnabled
        batteryValueLabel?.stringValue = "\(turbo.lowBatteryThreshold) %"
        batteryValueLabel?.textColor = turbo.lowBatteryEnabled ? UITheme.secondaryText : NSColor.tertiaryLabelColor

        tempStepper?.integerValue = turbo.highTempThreshold
        tempStepper?.isEnabled = turbo.highTempEnabled
        tempValueLabel?.stringValue = "\(turbo.highTempThreshold) °C"
        tempValueLabel?.textColor = turbo.highTempEnabled ? UITheme.secondaryText : NSColor.tertiaryLabelColor

        fanStepper?.integerValue = turbo.highFanThreshold
        fanStepper?.isEnabled = turbo.highFanEnabled
        fanValueLabel?.stringValue = "\(turbo.highFanThreshold)"
        fanValueLabel?.textColor = turbo.highFanEnabled ? UITheme.secondaryText : NSColor.tertiaryLabelColor

        let signature = turbo.appRules.map { "\($0.bundleID)|\($0.name)|\($0.action)" }.joined(separator: ";")
        if forceRules || signature != lastRulesSignature {
            lastRulesSignature = signature
            rebuildRules()
        }
    }

    private func rebuildRules() {
        guard let rulesStack else { return }
        rulesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if turbo.appRules.isEmpty {
            let empty = makeLabel(L("Приложения не выбраны.", "No applications selected."),
                                  font: UITheme.font(12), color: UITheme.secondaryText)
            rulesStack.addArrangedSubview(empty)
            return
        }
        for (index, rule) in turbo.appRules.enumerated() {
            let row = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            row.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
            let name = makeLabel(rule.name, font: UITheme.font(12.5))
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(name)
            row.addArrangedSubview(makeSpacer())
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: [L("Отключать Turbo", "Disable Turbo"), L("Включать Turbo", "Enable Turbo")])
            popup.selectItem(at: rule.action == "enable" ? 1 : 0)
            popup.tag = index
            popup.target = self
            popup.action = #selector(ruleActionChanged(_:))
            popup.translatesAutoresizingMaskIntoConstraints = false
            popup.widthAnchor.constraint(equalToConstant: 150).isActive = true
            row.addArrangedSubview(popup)
            let del = NSButton(title: "✕", target: self, action: #selector(ruleDeleteTapped(_:)))
            del.isBordered = false
            del.tag = index
            del.toolTip = L("Удалить правило", "Remove rule")
            row.addArrangedSubview(del)
            rulesStack.addArrangedSubview(row)
        }
    }

    // MARK: - Действия

    @objc private func checkboxChanged(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        let on = sender.state == .on
        switch key {
        case "applyOnLaunch": turbo.applyOnLaunch = on
        case "disableOnBattery": turbo.disableOnBattery = on
        case "lowBatteryEnabled": turbo.lowBatteryEnabled = on
        case "highTempEnabled": turbo.highTempEnabled = on
        case "highFanEnabled": turbo.highFanEnabled = on
        default: break
        }
        syncFromModel(forceRules: false)
    }

    @objc private func stepperChanged(_ sender: NSStepper) {
        switch sender.tag {
        case 1: turbo.lowBatteryThreshold = sender.integerValue
        case 2: turbo.highTempThreshold = sender.integerValue
        case 3: turbo.highFanThreshold = sender.integerValue
        default: break
        }
        syncFromModel(forceRules: false)
    }

    @objc private func ruleActionChanged(_ sender: NSPopUpButton) {
        guard sender.tag >= 0, sender.tag < turbo.appRules.count else { return }
        turbo.setAppRuleAction(turbo.appRules[sender.tag], action: sender.indexOfSelectedItem == 1 ? "enable" : "disable")
    }

    @objc private func ruleDeleteTapped(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < turbo.appRules.count else { return }
        turbo.removeAppRule(turbo.appRules[sender.tag])
    }

    @objc private func addAppTapped() {
        let panel = NSOpenPanel()
        panel.title = L("Выберите приложения", "Choose applications")
        panel.prompt = L("Добавить", "Add")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedFileTypes = ["app"]
        if panel.runModal() == .OK {
            for url in panel.urls {
                turbo.addAppRule(url: url)
            }
        }
    }

    @objc private func doneTapped() {
        close()
    }
}
