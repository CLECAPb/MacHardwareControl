import AppKit
import Combine
import Foundation

@MainActor
final class CoreTileView: NSView {
    let number: Int
    let threadsPerCore: Int
    let isSelected: Bool
    let isEnabled: Bool
    var onClick: (() -> Void)?

    private var hovering = false
    private var trackingArea: NSTrackingArea?

    init(number: Int, threadsPerCore: Int, isSelected: Bool, isEnabled: Bool) {
        self.number = number
        self.threadsPerCore = threadsPerCore
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 64).isActive = true
        toolTip = isSelected ? L("Оставить \(coresText(number))", "Keep \(coresText(number))")
                             : L("Выключить это ядро", "Turn off this core")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L("Ядро \(number)", "Core \(number)"))
        setAccessibilityValue(isSelected
            ? L("Включено, \(threadsText(threadsPerCore))", "On, \(threadsText(threadsPerCore))")
            : L("Выключено", "Off"))
        setAccessibilityHelp(L("Оставить \(coresText(number))", "Keep \(coresText(number))"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)

        // Фон
        if isSelected {
            UITheme.accent.withAlphaComponent(0.12).setFill()
        } else {
            NSColor.labelColor.withAlphaComponent(hovering && isEnabled ? 0.07 : 0.035).setFill()
        }
        path.fill()

        // Рамка
        let border = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        border.lineWidth = isSelected ? 1.5 : 1.0
        if !isSelected {
            border.setLineDash([4, 3], count: 2, phase: 0)
        }
        if isSelected {
            UITheme.accent.setStroke()
        } else {
            NSColor.labelColor.withAlphaComponent(hovering && isEnabled ? 0.20 : 0.10).setStroke()
        }
        border.stroke()

        let alpha: CGFloat = isEnabled ? 1.0 : 0.55
        let titleColor = (isSelected ? NSColor.labelColor : NSColor.secondaryLabelColor).withAlphaComponent(alpha)
        let title = L("Ядро \(number)", "Core \(number)") as NSString
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UITheme.font(13, .medium),
            .foregroundColor: titleColor,
        ]
        title.draw(at: NSPoint(x: 10, y: 9), withAttributes: titleAttrs)

        // Кружок-галочка справа
        let circleRect = NSRect(x: bounds.width - 10 - 15, y: 10, width: 15, height: 15)
        if isSelected {
            UITheme.accent.withAlphaComponent(alpha).setFill()
            NSBezierPath(ovalIn: circleRect).fill()
            let check = "✓" as NSString
            let checkAttrs: [NSAttributedString.Key: Any] = [
                .font: UITheme.font(10, .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(alpha),
            ]
            let cs = check.size(withAttributes: checkAttrs)
            check.draw(at: NSPoint(x: circleRect.midX - cs.width / 2, y: circleRect.midY - cs.height / 2 - 0.5),
                       withAttributes: checkAttrs)
        } else {
            UITheme.tertiaryText.withAlphaComponent(alpha).setStroke()
            let circle = NSBezierPath(ovalIn: circleRect.insetBy(dx: 0.75, dy: 0.75))
            circle.lineWidth = 1.2
            circle.stroke()
        }

        // Капсулы потоков
        let capsuleColor = isSelected ? UITheme.accent.withAlphaComponent(alpha)
                                      : NSColor.labelColor.withAlphaComponent(0.14 * alpha)
        capsuleColor.setFill()
        for i in 0..<max(threadsPerCore, 1) {
            let r = NSRect(x: 10 + CGFloat(i) * 20, y: 31, width: 16, height: 4)
            NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
        }

        // Подпись
        let subtitle = isSelected ? threadsText(threadsPerCore) : L("выключено", "off")
        let subColor = (isSelected ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor)
            .withAlphaComponent(alpha)
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: UITheme.font(11),
            .foregroundColor: subColor,
        ]
        (subtitle as NSString).draw(at: NSPoint(x: 10, y: 43), withAttributes: subAttrs)
    }
}

@MainActor
final class CorePaneController: NSViewController {
    let model: CoreModel
    private var cancellables = Set<AnyCancellable>()
    private var lastSignature = ""
    private var turboAutomationController: TurboAutomationWindowController?

    init(model: CoreModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: AppLayout.windowWidth,
                                        height: max(1, AppLayout.coreContentHeight(maxCores: HardwareProfile.shared.maxCores))))
        root.wantsLayer = true
        root.layer?.backgroundColor = UITheme.pageBackground.cgColor
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        model.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.reloadIfNeeded() }
            }
            .store(in: &cancellables)
        LanguageManager.shared.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.reloadIfNeeded() }
            }
            .store(in: &cancellables)
        TurboModel.shared.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.reloadIfNeeded() }
            }
            .store(in: &cancellables)
        LaunchManager.shared.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.reloadIfNeeded() }
            }
            .store(in: &cancellables)
        reloadIfNeeded()
    }

    private func reloadIfNeeded() {
        let st = model.status
        let lang = LanguageManager.shared.isEnglish ? "en" : "ru"
        let t = TurboModel.shared
        let sig = [
            "\(st?.supported ?? false)", "\(st?.max_cores ?? 0)", "\(st?.active_cores ?? 0)",
            "\(st?.active_threads ?? 0)", "\(st?.threads_per_core ?? 0)", "\(model.targetCores)",
            "\(model.isBusy)", "\(model.isApplied)", "\(model.canReset)", "\(model.canApply)", lang,
            t.statusTitle, "\(t.isEnabledForUI)", "\(t.isBusy)", "\(t.isToggleEnabled)",
            t.speedAndTempText, t.automationSummary, t.forcedOffText ?? "-",
            "\(LaunchManager.shared.accessMode.rawValue)", "\(LaunchManager.shared.helperUsable)",
        ].joined(separator: "|")
        if sig == lastSignature { return }
        lastSignature = sig
        rebuild()
    }

    private func rebuild() {
        view.subviews.forEach { $0.removeFromSuperview() }
        view.layer?.backgroundColor = UITheme.pageBackground.cgColor
        if let st = model.status {
            if st.supported && st.max_cores > 0 {
                buildMain(st)
            } else {
                buildMessage(icon: "⚠︎",
                             title: L("Отключение ядер недоступно", "Core control unavailable"),
                             message: L("Для управления ядрами на лету нужен Intel Mac с macOS 15 или новее.",
                                        "Live core control requires an Intel Mac with macOS 15 or later."))
            }
        } else {
            buildLoading()
        }
    }

    private func buildLoading() {
        let stack = makeStack(.vertical, spacing: 10, alignment: .centerX)
        let spinner = makeProgressIndicator()
        spinner.startAnimation(nil)
        let label = makeLabel(L("Читаем состояние процессора…", "Reading CPU state…"),
                              color: UITheme.secondaryText)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(label)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func buildMessage(icon: String, title: String, message: String) {
        let stack = makeStack(.vertical, spacing: 10, alignment: .centerX)
        let iconLabel = makeLabel(icon, font: UITheme.font(30), color: UITheme.secondaryText, alignment: .center)
        let titleLabel = makeLabel(title, font: UITheme.font(17, .semibold), alignment: .center)
        let body = makeLabel(message, font: UITheme.font(13), color: UITheme.secondaryText,
                             alignment: .center, wraps: true)
        body.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        stack.addArrangedSubview(iconLabel)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(body)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
        ])
    }

    private func buildMain(_ st: CoreStatus) {
        let outer = makeStack(.vertical, spacing: 0)
        pinToEdges(outer, in: view, insets: NSEdgeInsets(top: 8, left: 20, bottom: 10, right: 20))

        // Заголовок секции
        let header = makeLabel(L("Процессор", "Processor"), font: UITheme.font(15, .semibold))
        let headerWrap = NSView()
        headerWrap.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 8),
            header.topAnchor.constraint(equalTo: headerWrap.topAnchor, constant: 2),
            header.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor, constant: -2),
        ])
        outer.addArrangedSubview(headerWrap)
        outer.setCustomSpacing(8, after: headerWrap)

        // Карточка ядер
        let card = CardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        outer.addArrangedSubview(card)

        let cardStack = makeStack(.vertical, spacing: 0)
        pinToEdges(cardStack, in: card)

        let activeRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        let activeTitle = makeLabel(L("Сейчас активно", "Currently active"))
        let activeValue = makeLabel(activeSummary(st), color: UITheme.secondaryText)
        activeValue.font = UITheme.monoFont(13)
        activeValue.alignment = .right
        activeRow.addArrangedSubview(activeTitle)
        activeRow.addArrangedSubview(makeSpacer())
        activeRow.addArrangedSubview(activeValue)
        let activeWrap = wrapRow(activeRow, h: 14, v: 10)
        cardStack.addArrangedSubview(activeWrap)
        cardStack.addArrangedSubview(makeSeparatorLine())

        // Плитки
        let rows = (st.max_cores + 3) / 4
        let grid = makeStack(.vertical, spacing: 8)
        for row in 0..<rows {
            let rowStack = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            rowStack.distribution = .fillEqually
            for col in 0..<4 {
                let index = row * 4 + col
                if index < st.max_cores {
                    let tile = CoreTileView(
                        number: index + 1,
                        threadsPerCore: st.threads_per_core,
                        isSelected: index < model.targetCores,
                        isEnabled: !model.isBusy && st.supported
                    )
                    tile.onClick = { [weak self] in
                        self?.model.selectTarget(index + 1)
                    }
                    rowStack.addArrangedSubview(tile)
                } else {
                    let placeholder = NSView()
                    placeholder.translatesAutoresizingMaskIntoConstraints = false
                    placeholder.heightAnchor.constraint(equalToConstant: 64).isActive = true
                    rowStack.addArrangedSubview(placeholder)
                }
            }
            grid.addArrangedSubview(rowStack)
        }
        let gridWrap = NSView()
        gridWrap.translatesAutoresizingMaskIntoConstraints = false
        gridWrap.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: gridWrap.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: gridWrap.trailingAnchor, constant: -14),
            grid.topAnchor.constraint(equalTo: gridWrap.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: gridWrap.bottomAnchor, constant: -14),
        ])
        cardStack.addArrangedSubview(gridWrap)

        // Подписи под карточкой
        let footer = makeStack(.vertical, spacing: 3, alignment: .centerX)
        let f1 = makeLabel(L("Нажмите на ядро, чтобы оставить его и все предыдущие.",
                             "Click a core to keep it and all previous cores."),
                           font: UITheme.font(12.5), alignment: .center, wraps: true)
        let f2 = makeLabel(footnoteText(st), font: UITheme.font(12.5), alignment: .center, wraps: true)
        footer.addArrangedSubview(f1)
        footer.addArrangedSubview(f2)
        let footWrap = NSView()
        footWrap.translatesAutoresizingMaskIntoConstraints = false
        footWrap.addSubview(footer)
        NSLayoutConstraint.activate([
            footer.leadingAnchor.constraint(equalTo: footWrap.leadingAnchor, constant: 10),
            footer.trailingAnchor.constraint(equalTo: footWrap.trailingAnchor, constant: -10),
            footer.topAnchor.constraint(equalTo: footWrap.topAnchor, constant: 10),
            footer.bottomAnchor.constraint(equalTo: footWrap.bottomAnchor),
        ])
        outer.addArrangedSubview(footWrap)
        outer.setCustomSpacing(6, after: footWrap)

        // Секция Turbo Boost
        let turbo = TurboModel.shared
        let turboHeader = makeLabel("Turbo Boost", font: UITheme.font(15, .semibold))
        let turboHeaderWrap = NSView()
        turboHeaderWrap.translatesAutoresizingMaskIntoConstraints = false
        turboHeaderWrap.addSubview(turboHeader)
        NSLayoutConstraint.activate([
            turboHeader.leadingAnchor.constraint(equalTo: turboHeaderWrap.leadingAnchor, constant: 8),
            turboHeader.topAnchor.constraint(equalTo: turboHeaderWrap.topAnchor, constant: 2),
            turboHeader.bottomAnchor.constraint(equalTo: turboHeaderWrap.bottomAnchor, constant: -2),
        ])
        outer.addArrangedSubview(turboHeaderWrap)
        outer.setCustomSpacing(6, after: turboHeaderWrap)

        let turboCard = CardView()
        turboCard.translatesAutoresizingMaskIntoConstraints = false
        outer.addArrangedSubview(turboCard)
        let turboStack = makeStack(.vertical, spacing: 0)
        pinToEdges(turboStack, in: turboCard)

        let turboRow = makeStack(.horizontal, spacing: 10, alignment: .centerY)
        let turboIcon = NSImageView()
        turboIcon.translatesAutoresizingMaskIntoConstraints = false
        if #available(macOS 11.0, *) {
            turboIcon.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Turbo Boost")
            turboIcon.contentTintColor = turbo.isEnabledForUI ? .systemOrange : UITheme.secondaryText
            turboIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        } else {
            turboIcon.image = StatusIcon.boltImage()
            turboIcon.contentTintColor = turbo.isEnabledForUI ? .systemOrange : UITheme.secondaryText
        }
        NSLayoutConstraint.activate([
            turboIcon.widthAnchor.constraint(equalToConstant: 24),
            turboIcon.heightAnchor.constraint(equalToConstant: 24),
        ])
        let turboText = makeStack(.vertical, spacing: 1, alignment: .leading)
        let turboTitleRow = makeStack(.horizontal, spacing: 6, alignment: .centerY)
        turboTitleRow.addArrangedSubview(makeLabel("Turbo Boost", font: UITheme.font(13.5, .medium)))
        turboTitleRow.addArrangedSubview(makeLabel(turbo.statusTitle, font: UITheme.font(11.5, .medium),
                                                   color: turbo.isEnabledForUI ? .systemOrange : UITheme.secondaryText))
        turboTitleRow.addArrangedSubview(makeSpacer())
        let turboSubtitle = makeLabel(turbo.speedAndTempText, font: UITheme.font(11), color: UITheme.secondaryText)
        turboSubtitle.lineBreakMode = .byTruncatingTail
        turboSubtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        turboText.addArrangedSubview(turboTitleRow)
        turboText.addArrangedSubview(turboSubtitle)
        turboRow.addArrangedSubview(turboIcon)
        turboRow.addArrangedSubview(turboText)
        let turboSwitch = NSSwitch()
        turboSwitch.state = turbo.isEnabledForUI ? .on : .off
        turboSwitch.target = self
        turboSwitch.action = #selector(turboSwitchChanged(_:))
        turboSwitch.isEnabled = turbo.isToggleEnabled
        turboSwitch.translatesAutoresizingMaskIntoConstraints = false
        turboRow.addArrangedSubview(turboSwitch)
        turboStack.addArrangedSubview(wrapRow(turboRow, h: 14, v: 8))

        if let forced = turbo.forcedOffText {
            let forcedLabel = makeLabel(forced, font: UITheme.font(11), color: .systemOrange, wraps: true)
            forcedLabel.translatesAutoresizingMaskIntoConstraints = false
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(forcedLabel)
            NSLayoutConstraint.activate([
                forcedLabel.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                forcedLabel.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
                forcedLabel.topAnchor.constraint(equalTo: wrap.topAnchor),
                forcedLabel.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -6),
            ])
            turboStack.addArrangedSubview(wrap)
        }

        turboStack.addArrangedSubview(makeSeparatorLine())
        let autoRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        let autoLabel = makeLabel(turbo.automationSummary, font: UITheme.font(11), color: UITheme.secondaryText)
        autoLabel.lineBreakMode = .byTruncatingTail
        autoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        autoRow.addArrangedSubview(autoLabel)
        autoRow.addArrangedSubview(makeSpacer())
        let autoButton = makeBorderedButton(L("Автоматизация…", "Automation…"),
                                            target: self, action: #selector(turboAutomationTapped))
        autoButton.controlSize = .small
        autoRow.addArrangedSubview(autoButton)
        turboStack.addArrangedSubview(wrapRow(autoRow, h: 12, v: 7))

        let spacer = makeSpacer()
        outer.addArrangedSubview(spacer)
        spacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 8).isActive = true

        // Нижняя карточка с кнопками
        let bottomCard = CardView()
        bottomCard.translatesAutoresizingMaskIntoConstraints = false
        let resetTitle = L("Сброс", "Reset")
        let resetButton = makeBorderedButton(resetTitle, target: self, action: #selector(resetTapped))
        resetButton.isEnabled = model.canReset
        resetButton.toolTip = model.isFullPower
            ? L("Все ядра уже включены", "All cores are already on")
            : L("Сброс: включить все \(coresText(st.max_cores))", "Reset: turn on all \(coresText(st.max_cores))")

        let applyTitle: String
        if model.isBusy {
            applyTitle = L("Применяем…", "Applying…")
        } else if model.isApplied {
            applyTitle = L("Применено", "Applied")
        } else {
            applyTitle = L("Применить: \(coresText(model.targetCores)) · \(threadsText(model.targetThreads))",
                           "Apply: \(coresText(model.targetCores)) · \(threadsText(model.targetThreads))")
        }
        let applyButton = makeProminentButton(applyTitle, target: self, action: #selector(applyTapped))
        applyButton.isEnabled = model.canApply
        applyButton.toolTip = model.isApplied
            ? L("Выбранный режим уже действует", "This mode is already active")
            : L("Применить выбранное число ядер", "Apply the selected core count")

        let bottomRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        bottomRow.addArrangedSubview(resetButton)
        bottomRow.addArrangedSubview(makeSpacer())
        if model.isBusy {
            let spinner = makeProgressIndicator()
            spinner.startAnimation(nil)
            bottomRow.addArrangedSubview(spinner)
        }
        bottomRow.addArrangedSubview(applyButton)
        let bottomWrap = wrapRow(bottomRow, h: 12, v: 12)
        pinToEdges(bottomWrap, in: bottomCard)
        outer.addArrangedSubview(bottomCard)
        bottomCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
    }

    private func wrapRow(_ row: NSStackView, h: CGFloat, v: CGFloat) -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: h),
            row.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -h),
            row.topAnchor.constraint(equalTo: wrap.topAnchor, constant: v),
            row.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -v),
        ])
        return wrap
    }

    @objc private func resetTapped() { model.resetAll() }
    @objc private func applyTapped() { model.apply() }

    @objc private func turboSwitchChanged(_ sender: NSSwitch) {
        TurboModel.shared.userSetEnabled(sender.state == .on)
    }

    @objc private func turboAutomationTapped() {
        if turboAutomationController == nil {
            turboAutomationController = TurboAutomationWindowController()
        }
        turboAutomationController?.showWindow(nil)
        turboAutomationController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
