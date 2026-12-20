import AppKit
import Combine
import Foundation

struct MetricValue: Identifiable {
    let id: String
    let title: String
    let value: String
    let unit: String
    let available: Bool
}

@MainActor
final class MetricTileView: NSView {
    let title: String
    let value: String
    let unit: String
    let available: Bool

    init(title: String, value: String, unit: String, available: Bool) {
        self.title = title
        self.value = value
        self.unit = unit
        self.available = available
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 58).isActive = true
        setAccessibilityElement(true)
        setAccessibilityLabel("\(title): \(value) \(unit)")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        NSColor.labelColor.withAlphaComponent(0.035).setFill()
        path.fill()
        let border = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        border.lineWidth = 1
        NSColor.labelColor.withAlphaComponent(0.08).setStroke()
        border.stroke()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UITheme.font(11),
            .foregroundColor: UITheme.secondaryText,
        ]
        (title as NSString).draw(at: NSPoint(x: 10, y: 8), withAttributes: titleAttrs)

        let valueColor = available ? NSColor.labelColor : UITheme.tertiaryText
        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: UITheme.monoFont(16, .semibold),
            .foregroundColor: valueColor,
        ]
        let valueStr = value as NSString
        valueStr.draw(at: NSPoint(x: 10, y: 29), withAttributes: valueAttrs)
        if !unit.isEmpty {
            let unitAttrs: [NSAttributedString.Key: Any] = [
                .font: UITheme.font(11),
                .foregroundColor: UITheme.secondaryText,
            ]
            let size = valueStr.size(withAttributes: valueAttrs)
            (unit as NSString).draw(at: NSPoint(x: 10 + size.width + 3, y: 33), withAttributes: unitAttrs)
        }
    }
}

@MainActor
final class GpuPaneController: NSViewController {
    let model: GpuModel
    private var cancellables = Set<AnyCancellable>()
    private var lastSignature = ""
    private var modeControl: NSSegmentedControl?

    init(model: GpuModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: AppLayout.windowWidth, height: AppLayout.gpuContentHeight))
        root.wantsLayer = true
        root.layer?.backgroundColor = UITheme.pageBackground.cgColor
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        model.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reloadIfNeeded() } }
            .store(in: &cancellables)
        LanguageManager.shared.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reloadIfNeeded() } }
            .store(in: &cancellables)
        reloadIfNeeded()
    }

    private func reloadIfNeeded() {
        let st = model.status
        let lang = LanguageManager.shared.isEnglish ? "en" : "ru"
        var stats = ""
        if let s = st {
            let amd = s.stat(for: "amd")
            let intel = s.stat(for: "intel")
            let parts: [String] = [
                String(amd?.powered_off ?? true),
                String(intel?.powered_off ?? true),
                String(amd?.utilization_pct ?? -1),
                String(intel?.utilization_pct ?? -1),
                String(Int(s.temps.gpu_c ?? -1)),
            ]
            stats = parts.joined(separator: ",")
        }
        var fans = ""
        if let s = st {
            fans = s.fans.map { "\($0.index):\(Int($0.rpm.rounded()))" }.joined(separator: ",")
        }
        let stFlag = st != nil ? "1" : "0"
        let sig: String = [
            stFlag,
            "\(model.modeSupported)",
            "\(model.selectedMode ?? -1)",
            "\(model.isBusy)",
            "\(model.isModeApplied)",
            "\(model.isAutoActive)",
            "\(model.canApplyMode)",
            "\(model.canResetToAuto)",
            stats,
            fans,
            lang,
        ].joined(separator: "|")
        if sig == lastSignature { return }
        lastSignature = sig
        rebuild()
    }

    private func rebuild() {
        view.subviews.forEach { $0.removeFromSuperview() }
        modeControl = nil
        view.layer?.backgroundColor = UITheme.pageBackground.cgColor
        guard let st = model.status else { buildLoading(); return }
        buildMain(st)
    }

    private func buildLoading() {
        let stack = makeStack(.vertical, spacing: 10, alignment: .centerX)
        let spinner = makeProgressIndicator()
        spinner.startAnimation(nil)
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(makeLabel(L("Читаем состояние видеокарт…", "Reading GPU state…"),
                                           color: UITheme.secondaryText))
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func buildMain(_ st: GpuStatus) {
        let outer = makeStack(.vertical, spacing: 0)
        pinToEdges(outer, in: view, insets: NSEdgeInsets(top: 8, left: 20, bottom: 10, right: 20))

        let header = makeSectionHeader(L("Видеокарты", "GPUs"))
        outer.addArrangedSubview(header)
        outer.setCustomSpacing(8, after: header)

        // Карточка видеокарт и показателей
        let card = CardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        outer.addArrangedSubview(card)
        let cardStack = makeStack(.vertical, spacing: 0)
        pinToEdges(cardStack, in: card)

        if model.devices.isEmpty {
            let empty = makeLabel(L("Видеокарты не найдены", "No GPUs found"), color: UITheme.secondaryText)
            cardStack.addArrangedSubview(wrapRow(makeStack(.horizontal, spacing: 8), h: 14, v: 12, content: empty))
        } else {
            for (index, device) in model.devices.enumerated() {
                let row = makeDeviceRow(device, stats: st.stat(for: device.id))
                cardStack.addArrangedSubview(wrapRow(row, h: 14, v: 9))
                if index < model.devices.count - 1 || !metrics(st).isEmpty {
                    let line = SeparatorLine()
                    let inset = NSView()
                    inset.translatesAutoresizingMaskIntoConstraints = false
                    inset.addSubview(line)
                    NSLayoutConstraint.activate([
                        line.leadingAnchor.constraint(equalTo: inset.leadingAnchor, constant: 14),
                        line.trailingAnchor.constraint(equalTo: inset.trailingAnchor, constant: -14),
                        line.topAnchor.constraint(equalTo: inset.topAnchor),
                        line.bottomAnchor.constraint(equalTo: inset.bottomAnchor),
                    ])
                    cardStack.addArrangedSubview(inset)
                }
            }
        }

        let items = metrics(st)
        if !items.isEmpty {
            let rows = (items.count + 3) / 4
            let grid = makeStack(.vertical, spacing: 8)
            for row in 0..<rows {
                let rowStack = makeStack(.horizontal, spacing: 8, alignment: .centerY)
                rowStack.distribution = .fillEqually
                for col in 0..<4 {
                    let idx = row * 4 + col
                    if idx < items.count {
                        let m = items[idx]
                        rowStack.addArrangedSubview(MetricTileView(title: m.title, value: m.value,
                                                                    unit: m.unit, available: m.available))
                    } else {
                        let placeholder = NSView()
                        placeholder.translatesAutoresizingMaskIntoConstraints = false
                        placeholder.heightAnchor.constraint(equalToConstant: 58).isActive = true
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
        }

        let footer = makeCenteredFooter(monitoringFooter(st))
        outer.addArrangedSubview(footer)

        if model.modeSupported {
            let modeHeader = makeSectionHeader(L("Режим графики", "Graphics mode"))
            let headerWrap = NSView()
            headerWrap.translatesAutoresizingMaskIntoConstraints = false
            headerWrap.addSubview(modeHeader)
            NSLayoutConstraint.activate([
                modeHeader.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor),
                modeHeader.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor),
                modeHeader.topAnchor.constraint(equalTo: headerWrap.topAnchor, constant: 14),
                modeHeader.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor),
            ])
            outer.addArrangedSubview(headerWrap)
            outer.setCustomSpacing(8, after: headerWrap)

            let modeCard = CardView()
            modeCard.translatesAutoresizingMaskIntoConstraints = false
            outer.addArrangedSubview(modeCard)
            let modeStack = makeStack(.vertical, spacing: 0)
            pinToEdges(modeStack, in: modeCard)

            let modeRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            modeRow.addArrangedSubview(makeLabel(L("Режим", "Mode")))
            modeRow.addArrangedSubview(makeSpacer())
            let labels = gpuModesInOrder.map { gpuModeShortLabel($0) }
            let tips = gpuModesInOrder.map { gpuModeFullLabel($0) }
            let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: self,
                                         action: #selector(modeSegmentChanged(_:)))
            seg.segmentStyle = .automatic
            seg.selectedSegment = gpuModesInOrder.firstIndex(where: { $0 == model.selectedMode }) ?? -1
            seg.isEnabled = !model.isBusy
            seg.translatesAutoresizingMaskIntoConstraints = false
            for (i, tip) in tips.enumerated() where i < seg.segmentCount {
                seg.setToolTip(tip, forSegment: i)
            }
            modeRow.addArrangedSubview(seg)
            modeControl = seg
            modeStack.addArrangedSubview(wrapRow(modeRow, h: 14, v: 9))
            modeStack.addArrangedSubview(makeSeparatorLine())

            let currentRow = makeStack(.horizontal, spacing: 6, alignment: .centerY)
            currentRow.addArrangedSubview(makeLabel(L("Сейчас", "Current")))
            currentRow.addArrangedSubview(makeSpacer())
            if model.isModeApplied {
                let check = makeLabel("✓", font: UITheme.font(13, .bold), color: UITheme.positive)
                currentRow.addArrangedSubview(check)
            }
            let currentLabel = makeLabel(model.currentModeText, color: UITheme.secondaryText, alignment: .right)
            currentLabel.font = UITheme.monoFont(13)
            currentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            currentRow.addArrangedSubview(currentLabel)
            modeStack.addArrangedSubview(wrapRow(currentRow, h: 14, v: 9))

            outer.addArrangedSubview(makeCenteredFooter(gpuModeDescription(model.selectedMode)))

            let spacer = makeSpacer()
            outer.addArrangedSubview(spacer)
            spacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 8).isActive = true

            // Нижняя карточка
            let bottomCard = CardView()
            bottomCard.translatesAutoresizingMaskIntoConstraints = false
            let resetButton = makeBorderedButton(L("Сброс", "Reset"), target: self, action: #selector(resetTapped))
            resetButton.isEnabled = model.canResetToAuto
            resetButton.toolTip = model.isAutoActive
                ? L("Автоматическое переключение уже включено", "Automatic switching is already on")
                : L("Сброс к автоматическому режиму графики", "Reset to automatic graphics mode")

            let applyTitle: String
            if model.isBusy {
                applyTitle = L("Применяем…", "Applying…")
            } else if model.isModeApplied {
                applyTitle = L("Применено", "Applied")
            } else if let mode = model.selectedMode {
                applyTitle = L("Применить: \(gpuModeShortLabel(mode))", "Apply: \(gpuModeShortLabel(mode))")
            } else {
                applyTitle = L("Применить", "Apply")
            }
            let applyButton = makeProminentButton(applyTitle, target: self, action: #selector(applyTapped))
            applyButton.isEnabled = model.canApplyMode
            applyButton.toolTip = model.isModeApplied
                ? L("Выбранный режим уже действует", "This mode is already active")
                : L("Потребуется пароль администратора", "May require an administrator password")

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
        } else {
            outer.addArrangedSubview(makeSpacer())
        }
    }

    private func makeSectionHeader(_ title: String) -> NSView {
        let header = makeLabel(title, font: UITheme.font(15, .semibold))
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 8),
            header.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 2),
            header.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
        ])
        return wrap
    }

    private func makeCenteredFooter(_ text: String) -> NSView {
        let label = makeLabel(text, font: UITheme.font(12.5), alignment: .center, wraps: true)
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    private func wrapRow(_ row: NSStackView, h: CGFloat, v: CGFloat, content: NSView? = nil) -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        if let content {
            row.addArrangedSubview(content)
        }
        wrap.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: h),
            row.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -h),
            row.topAnchor.constraint(equalTo: wrap.topAnchor, constant: v),
            row.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -v),
        ])
        return wrap
    }

    private func makeDeviceRow(_ device: GpuDeviceInfo, stats: GpuAccelStats?) -> NSStackView {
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
        let left = makeStack(.vertical, spacing: 2, alignment: .leading)
        left.addArrangedSubview(makeLabel(device.name, font: UITheme.font(13, .medium)))
        let sub = makeLabel(device.subtitle, font: UITheme.font(11), color: UITheme.secondaryText, wraps: true)
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        left.addArrangedSubview(sub)
        let right = makeStack(.horizontal, spacing: 5, alignment: .centerY)
        let dot = DotView(color: active ? UITheme.positive : UITheme.tertiaryText)
        right.addArrangedSubview(dot)
        let stLabel = makeLabel(statusText, font: UITheme.font(11, .medium), color: UITheme.secondaryText)
        stLabel.font = UITheme.monoFont(11, .medium)
        right.addArrangedSubview(stLabel)
        right.setContentHuggingPriority(.required, for: .horizontal)
        right.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = makeStack(.horizontal, spacing: 10, alignment: .centerY)
        row.addArrangedSubview(left)
        row.addArrangedSubview(makeSpacer())
        row.addArrangedSubview(right)
        return row
    }

    private func metrics(_ st: GpuStatus) -> [MetricValue] {
        let amd = st.stat(for: "amd")
        let active = amd.map { !$0.powered_off } ?? false
        var items: [MetricValue] = []
        let mhz = L("МГц", "MHz")
        let watt = L("Вт", "W")
        let rpm = L("об/мин", "rpm")

        let loadTitle = L("Загрузка", "Load")
        if active, let util = amd?.utilization_pct {
            items.append(MetricValue(id: "util", title: loadTitle, value: "\(util)", unit: "%", available: true))
        } else {
            items.append(MetricValue(id: "util", title: loadTitle, value: "—", unit: "", available: false))
        }

        let coreTitle = L("Частота ядра", "Core clock")
        if active, let clock = amd?.core_clock_mhz {
            items.append(MetricValue(id: "core", title: coreTitle, value: "\(clock)", unit: mhz, available: true))
        } else {
            items.append(MetricValue(id: "core", title: coreTitle, value: "—", unit: "", available: false))
        }

        let memTitle = L("Частота памяти", "Memory clock")
        if active, let clock = amd?.memory_clock_mhz {
            items.append(MetricValue(id: "mem", title: memTitle, value: "\(clock)", unit: mhz, available: true))
        } else {
            items.append(MetricValue(id: "mem", title: memTitle, value: "—", unit: "", available: false))
        }

        let powerTitle = L("Потребление", "Power")
        if active, let power = amd?.power_w {
            items.append(MetricValue(id: "power", title: powerTitle, value: "\(power)", unit: watt, available: true))
        } else {
            items.append(MetricValue(id: "power", title: powerTitle, value: "—", unit: "", available: false))
        }

        let tempTitle = L("Температура", "Temperature")
        if let temp = amd?.temperature_c {
            items.append(MetricValue(id: "temp", title: tempTitle, value: "\(temp)", unit: "°C", available: true))
        } else if let smcTemp = st.temps.gpu_c {
            items.append(MetricValue(id: "temp", title: tempTitle, value: "\(Int(smcTemp.rounded()))", unit: "°C", available: true))
        } else {
            items.append(MetricValue(id: "temp", title: tempTitle, value: "—", unit: "", available: false))
        }

        let vramTitle = L("Видеопамять", "VRAM")
        if active, let used = amd?.vram_used_bytes {
            items.append(MetricValue(id: "vram", title: vramTitle, value: formatVramUsed(used), unit: "", available: true))
        } else {
            items.append(MetricValue(id: "vram", title: vramTitle, value: "—", unit: "", available: false))
        }

        for fan in st.fans.sorted(by: { $0.index < $1.index }) {
            items.append(MetricValue(id: "fan\(fan.index)",
                                     title: L("Вентилятор \(fan.index + 1)", "Fan \(fan.index + 1)"),
                                     value: "\(Int(fan.rpm.rounded()))", unit: rpm, available: true))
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

    @objc private func modeSegmentChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0, idx < gpuModesInOrder.count else { return }
        model.selectMode(gpuModesInOrder[idx])
    }

    @objc private func resetTapped() { model.resetToAuto() }
    @objc private func applyTapped() { model.applySelectedMode() }
}

@MainActor
final class DotView: NSView {
    let color: NSColor
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 7).isActive = true
        heightAnchor.constraint(equalToConstant: 7).isActive = true
        wantsLayer = true
        layer?.cornerRadius = 3.5
        layer?.backgroundColor = color.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = color.cgColor
    }
}
