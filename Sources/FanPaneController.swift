import AppKit
import Combine
import Foundation

private let kCurveTempMin: Double = 30
private let kCurveTempMax: Double = 100
private let kCurveMinGap: Double = 5
private let kGraphHeight: CGFloat = 148

// MARK: - График кривой вентилятора

@MainActor
final class FanCurveView: NSView {
    var points: [FanCurvePoint] = [] {
        didSet { needsDisplay = true }
    }
    var minRPM: Double = 0
    var maxRPM: Double = 6000
    var controlTemp: Double? {
        didSet { needsDisplay = true }
    }
    var activePoint: Int? {
        didSet {
            needsDisplay = true
            onActivePointChanged?()
        }
    }
    var onPointsChanged: (([FanCurvePoint]) -> Void)?
    var onActivePointChanged: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: kGraphHeight).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L("График кривой вентилятора", "Fan curve graph"))
        setAccessibilityHelp(L("Перетаскивайте точки: по горизонтали температура, по вертикали обороты",
                               "Drag points: horizontal is temperature, vertical is fan speed"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func plotRect() -> CGRect {
        let left: CGFloat = 43
        let right: CGFloat = 12
        let top: CGFloat = 6
        let bottom: CGFloat = 21
        return CGRect(x: left, y: top,
                      width: max(bounds.width - left - right, 10),
                      height: max(bounds.height - top - bottom, 10))
    }

    private func x(forTemp temp: Double, _ rect: CGRect) -> CGFloat {
        let t = (temp - kCurveTempMin) / (kCurveTempMax - kCurveTempMin)
        return rect.minX + CGFloat(min(max(t, 0), 1)) * rect.width
    }

    private func y(forRPM rpm: Double, _ rect: CGRect) -> CGFloat {
        let span = max(maxRPM - minRPM, 1)
        let k = (rpm - minRPM) / span
        return rect.maxY - CGFloat(min(max(k, 0), 1)) * rect.height
    }

    private func temp(forX x: CGFloat, _ rect: CGRect) -> Double {
        let k = Double((x - rect.minX) / max(rect.width, 1))
        return kCurveTempMin + min(max(k, 0), 1) * (kCurveTempMax - kCurveTempMin)
    }

    private func rpm(forY y: CGFloat, _ rect: CGRect) -> Double {
        let k = Double((rect.maxY - y) / max(rect.height, 1))
        return minRPM + min(max(k, 0), 1) * (maxRPM - minRPM)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = plotRect()
        let accent = UITheme.accent
        let separator = UITheme.separator
        let secondary = UITheme.secondaryText

        // Фон области графика
        let bgPath = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSColor.labelColor.withAlphaComponent(0.025).setFill()
        bgPath.fill()

        // Горизонтальная сетка и подписи оборотов
        let fractions: [Double] = [0, 1.0 / 3.0, 2.0 / 3.0, 1.0]
        for fraction in fractions {
            let rpmValue = minRPM + fraction * (maxRPM - minRPM)
            let py = y(forRPM: rpmValue, rect)
            let line = NSBezierPath()
            line.move(to: NSPoint(x: rect.minX, y: py))
            line.line(to: NSPoint(x: rect.maxX, y: py))
            line.lineWidth = 0.6
            separator.withAlphaComponent(0.55).setStroke()
            line.stroke()

            let label = "\(Int(rpmValue.rounded()))" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UITheme.monoFont(9.5),
                .foregroundColor: secondary,
            ]
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: rect.minX - 6 - size.width, y: py - size.height / 2),
                       withAttributes: attrs)
        }

        // Вертикальная сетка и подписи температуры
        for tick in [Double(40), 60, 80, 100] {
            let px = x(forTemp: tick, rect)
            let line = NSBezierPath()
            line.move(to: NSPoint(x: px, y: rect.minY))
            line.line(to: NSPoint(x: px, y: rect.maxY))
            line.lineWidth = 0.6
            separator.withAlphaComponent(0.55).setStroke()
            line.stroke()

            let label = "\(Int(tick))°" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UITheme.monoFont(9.5),
                .foregroundColor: secondary,
            ]
            let size = label.size(withAttributes: attrs)
            var lx = px - size.width / 2
            if tick == 100 { lx = min(lx, rect.maxX - size.width) }
            label.draw(at: NSPoint(x: lx, y: rect.maxY + 5), withAttributes: attrs)
        }

        // Кривая
        if points.count >= 2, let first = points.first, let last = points.last {
            var curvePoints: [CGPoint] = []
            curvePoints.append(CGPoint(x: rect.minX,
                                       y: y(forRPM: min(max(first.rpm, minRPM), maxRPM), rect)))
            for p in points {
                curvePoints.append(CGPoint(x: x(forTemp: p.temp, rect),
                                           y: y(forRPM: p.rpm, rect)))
            }
            curvePoints.append(CGPoint(x: rect.maxX,
                                       y: y(forRPM: min(max(last.rpm, minRPM), maxRPM), rect)))

            // Заливка под кривой
            let area = NSBezierPath()
            area.move(to: NSPoint(x: rect.minX, y: rect.maxY))
            for p in curvePoints { area.line(to: NSPoint(x: p.x, y: p.y)) }
            area.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
            area.close()
            accent.withAlphaComponent(0.12).setFill()
            area.fill()

            // Линия кривой
            let line = NSBezierPath()
            line.move(to: NSPoint(x: curvePoints[0].x, y: curvePoints[0].y))
            for p in curvePoints.dropFirst() { line.line(to: NSPoint(x: p.x, y: p.y)) }
            line.lineWidth = 2.0
            line.lineCapStyle = .round
            line.lineJoinStyle = .round
            accent.setStroke()
            line.stroke()
        }

        // Рамка
        let frame = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        frame.lineWidth = 1
        separator.withAlphaComponent(0.8).setStroke()
        frame.stroke()

        // Текущая температура
        if let temp = controlTemp {
            let clamped = min(max(temp, kCurveTempMin), kCurveTempMax)
            let px = x(forTemp: clamped, rect)
            let marker = NSBezierPath()
            marker.move(to: NSPoint(x: px, y: rect.minY))
            marker.line(to: NSPoint(x: px, y: rect.maxY))
            marker.lineWidth = 1
            marker.setLineDash([3, 3], count: 2, phase: 0)
            NSColor.labelColor.withAlphaComponent(0.28).setStroke()
            marker.stroke()

            let currentRPM = fanCurveEvaluate(points: points, temp: temp, minRPM: minRPM, maxRPM: maxRPM)
            let py = y(forRPM: currentRPM, rect)
            let dotRect = NSRect(x: px - 4.5, y: py - 4.5, width: 9, height: 9)
            let dot = NSBezierPath(ovalIn: dotRect)
            UITheme.positive.setFill()
            dot.fill()
            let dotBorder = NSBezierPath(ovalIn: dotRect)
            dotBorder.lineWidth = 1.5
            NSColor.white.setStroke()
            dotBorder.stroke()
        }

        // Точки кривой
        for (index, point) in points.enumerated() {
            let center = NSPoint(x: x(forTemp: point.temp, rect), y: y(forRPM: point.rpm, rect))
            let isActive = activePoint == index
            let radius: CGFloat = isActive ? 8 : 6.5
            if isActive {
                let ringRect = NSRect(x: center.x - 12, y: center.y - 12, width: 24, height: 24)
                let ring = NSBezierPath(ovalIn: ringRect)
                ring.lineWidth = 2
                accent.withAlphaComponent(0.35).setStroke()
                ring.stroke()
            }
            let circleRect = NSRect(x: center.x - radius, y: center.y - radius,
                                    width: radius * 2, height: radius * 2)
            let circle = NSBezierPath(ovalIn: circleRect)
            accent.setFill()
            circle.fill()
            let border = NSBezierPath(ovalIn: circleRect)
            border.lineWidth = 2
            NSColor.white.setStroke()
            border.stroke()
        }
    }

    // MARK: Перетаскивание

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = plotRect()
        var bestIndex: Int?
        var bestDistance: CGFloat = 28
        for (i, p) in points.enumerated() {
            let center = NSPoint(x: x(forTemp: p.temp, rect), y: y(forRPM: p.rpm, rect))
            let distance = hypot(center.x - point.x, center.y - point.y)
            if distance <= bestDistance {
                bestDistance = distance
                bestIndex = i
            }
        }
        activePoint = bestIndex
    }

    override func mouseDragged(with event: NSEvent) {
        guard let current = activePoint, current >= 0, current < points.count else { return }
        let point = convert(event.locationInWindow, from: nil)
        let rect = plotRect()
        let lower = current == 0 ? kCurveTempMin : points[current - 1].temp + kCurveMinGap
        let upper = current == points.count - 1 ? kCurveTempMax : points[current + 1].temp - kCurveMinGap
        var newTemp = temp(forX: point.x, rect)
        newTemp = min(max(newTemp, lower), upper)
        newTemp = min(max(newTemp.rounded(), lower), upper)

        var newRPM = rpm(forY: point.y, rect)
        if newRPM <= minRPM {
            newRPM = minRPM
        } else if newRPM >= maxRPM {
            newRPM = maxRPM
        } else {
            newRPM = min(max((newRPM / 10).rounded() * 10, minRPM), maxRPM)
        }
        if points[current].temp != newTemp || points[current].rpm != newRPM {
            var updated = points
            updated[current].temp = newTemp
            updated[current].rpm = newRPM
            points = updated
            onPointsChanged?(updated)
        }
    }

    override func mouseUp(with event: NSEvent) {
        activePoint = nil
    }
}

// MARK: - Вкладка «Вентиляторы»

@MainActor
final class FanPaneController: NSViewController {
    let model: FanModel
    private var cancellables = Set<AnyCancellable>()
    private var structuralSignature = ""
    private var selectedFanIndex = 0

    private var cpuTempLabel: NSTextField?
    private var gpuTempLabel: NSTextField?
    private var fanRowRefs: [(index: Int, rpmLabel: NSTextField, captionLabel: NSTextField)] = []
    private var curveView: FanCurveView?
    private var infoLabel: NSTextField?
    private var autoButton: NSButton?
    private var maxButton: NSButton?
    private var applyButton: NSButton?
    private var spinner: NSProgressIndicator?

    init(model: FanModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: AppLayout.windowWidth, height: AppLayout.fanContentHeight))
        root.wantsLayer = true
        root.layer?.backgroundColor = UITheme.pageBackground.cgColor
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        model.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
            .store(in: &cancellables)
        LanguageManager.shared.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refresh(forceStructure: true) } }
            .store(in: &cancellables)
        refresh(forceStructure: true)
    }

    private var selectedFan: Int {
        let fans = model.fans
        if fans.contains(where: { $0.index == selectedFanIndex }) { return selectedFanIndex }
        return fans.first?.index ?? 0
    }

    private func refresh(forceStructure: Bool = false) {
        let lang = LanguageManager.shared.isEnglish ? "en" : "ru"
        let fanKey = model.fans.map { "\($0.index):\($0.min_rpm ?? 0):\($0.max_rpm ?? 0)" }.joined(separator: ",")
        let sig = [
            model.status != nil ? "1" : "0", "\(model.fans.count)", fanKey, "\(selectedFan)",
            model.mode.rawValue, "\(model.isBusy)", lang,
        ].joined(separator: "|")
        if forceStructure || sig != structuralSignature {
            structuralSignature = sig
            rebuild()
        }
        updateDynamic()
    }

    private func rebuild() {
        view.subviews.forEach { $0.removeFromSuperview() }
        cpuTempLabel = nil
        gpuTempLabel = nil
        fanRowRefs = []
        curveView = nil
        infoLabel = nil
        autoButton = nil
        maxButton = nil
        applyButton = nil
        spinner = nil
        view.layer?.backgroundColor = UITheme.pageBackground.cgColor

        guard let st = model.status else {
            buildLoading()
            return
        }
        if model.fans.isEmpty {
            buildNoFans()
            return
        }
        buildMain(st)
    }

    private func buildLoading() {
        let stack = makeStack(.vertical, spacing: 10, alignment: .centerX)
        let p = makeProgressIndicator()
        p.startAnimation(nil)
        stack.addArrangedSubview(p)
        stack.addArrangedSubview(makeLabel(L("Читаем состояние вентиляторов…", "Reading fan state…"),
                                           color: UITheme.secondaryText))
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func buildNoFans() {
        let stack = makeStack(.vertical, spacing: 10, alignment: .centerX)
        stack.addArrangedSubview(makeLabel("✿", font: UITheme.font(30), color: UITheme.secondaryText, alignment: .center))
        stack.addArrangedSubview(makeLabel(L("Управляемые вентиляторы не найдены", "No controllable fans found"),
                                           font: UITheme.font(17, .semibold), alignment: .center))
        let body = makeLabel(L("На этом Mac нет доступных через AppleSMC вентиляторов с поддержкой управления.",
                               "This Mac has no fans exposed via AppleSMC with speed control support."),
                             font: UITheme.font(13), color: UITheme.secondaryText, alignment: .center, wraps: true)
        body.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        stack.addArrangedSubview(body)
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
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

    private func insetSeparator() -> NSView {
        let line = SeparatorLine()
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
            line.topAnchor.constraint(equalTo: wrap.topAnchor),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    private func rowWrap(_ row: NSStackView, h: CGFloat, v: CGFloat) -> NSView {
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

    private func buildMain(_ st: GpuStatus) {
        let outer = makeStack(.vertical, spacing: 0)
        pinToEdges(outer, in: view, insets: NSEdgeInsets(top: 8, left: 20, bottom: 10, right: 20))

        let header = makeSectionHeader(L("Вентиляторы", "Fans"))
        outer.addArrangedSubview(header)
        outer.setCustomSpacing(8, after: header)

        // Карточка вентиляторов
        let card = CardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        outer.addArrangedSubview(card)
        let cardStack = makeStack(.vertical, spacing: 0)
        pinToEdges(cardStack, in: card)

        let cpuRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        cpuRow.addArrangedSubview(makeLabel(L("Температура CPU", "CPU temperature")))
        cpuRow.addArrangedSubview(makeSpacer())
        let cpuVal = makeLabel(model.cpuTempText, color: UITheme.secondaryText, alignment: .right)
        cpuVal.font = UITheme.monoFont(13)
        cpuRow.addArrangedSubview(cpuVal)
        cpuTempLabel = cpuVal
        cardStack.addArrangedSubview(rowWrap(cpuRow, h: 14, v: 8))
        cardStack.addArrangedSubview(insetSeparator())

        let gpuRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        gpuRow.addArrangedSubview(makeLabel(L("Температура GPU", "GPU temperature")))
        gpuRow.addArrangedSubview(makeSpacer())
        let gpuVal = makeLabel(model.gpuTempText, color: UITheme.secondaryText, alignment: .right)
        gpuVal.font = UITheme.monoFont(13)
        gpuRow.addArrangedSubview(gpuVal)
        gpuTempLabel = gpuVal
        cardStack.addArrangedSubview(rowWrap(gpuRow, h: 14, v: 8))

        for fan in model.fans {
            cardStack.addArrangedSubview(insetSeparator())
            let left = makeStack(.vertical, spacing: 2, alignment: .leading)
            left.addArrangedSubview(makeLabel(L("Вентилятор \(fan.index + 1)", "Fan \(fan.index + 1)"),
                                              font: UITheme.font(13, .medium)))
            let caption = makeLabel("", font: UITheme.font(11), color: UITheme.secondaryText)
            left.addArrangedSubview(caption)
            let right = makeStack(.horizontal, spacing: 3, alignment: .lastBaseline)
            let rpmLabel = makeLabel("", font: UITheme.monoFont(17, .semibold), alignment: .right)
            right.addArrangedSubview(rpmLabel)
            right.addArrangedSubview(makeLabel(L("об/мин", "rpm"), font: UITheme.font(11), color: UITheme.secondaryText))
            let row = makeStack(.horizontal, spacing: 10, alignment: .centerY)
            row.addArrangedSubview(left)
            row.addArrangedSubview(makeSpacer())
            row.addArrangedSubview(right)
            cardStack.addArrangedSubview(rowWrap(row, h: 14, v: 7))
            fanRowRefs.append((fan.index, rpmLabel, caption))
        }

        // Секция кривой
        let curveHeader = makeSectionHeader(L("Кривая вентиляторов", "Fan curve"))
        let curveHeaderWrap = NSView()
        curveHeaderWrap.translatesAutoresizingMaskIntoConstraints = false
        curveHeaderWrap.addSubview(curveHeader)
        NSLayoutConstraint.activate([
            curveHeader.leadingAnchor.constraint(equalTo: curveHeaderWrap.leadingAnchor),
            curveHeader.trailingAnchor.constraint(equalTo: curveHeaderWrap.trailingAnchor),
            curveHeader.topAnchor.constraint(equalTo: curveHeaderWrap.topAnchor, constant: 14),
            curveHeader.bottomAnchor.constraint(equalTo: curveHeaderWrap.bottomAnchor),
        ])
        outer.addArrangedSubview(curveHeaderWrap)
        outer.setCustomSpacing(8, after: curveHeaderWrap)

        let curveCard = CardView()
        curveCard.translatesAutoresizingMaskIntoConstraints = false
        outer.addArrangedSubview(curveCard)
        let curveStack = makeStack(.vertical, spacing: 4)
        let curveInset: CGFloat = 14
        pinToEdges(curveStack, in: curveCard, insets: NSEdgeInsets(top: 10, left: curveInset, bottom: 10, right: curveInset))

        let fans = model.fans
        let fanIndex = selectedFan
        if fans.count > 1 {
            let selectorRow = makeStack(.horizontal, spacing: 12, alignment: .centerY)
            selectorRow.addArrangedSubview(makeLabel(L("Кривая для", "Curve for")))
            selectorRow.addArrangedSubview(makeSpacer())
            let labels = fans.map { L("Вентилятор \($0.index + 1)", "Fan \($0.index + 1)") }
            let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: self,
                                         action: #selector(fanSegmentChanged(_:)))
            seg.segmentStyle = .automatic
            seg.selectedSegment = fans.firstIndex(where: { $0.index == fanIndex }) ?? -1
            seg.translatesAutoresizingMaskIntoConstraints = false
            for (i, fan) in fans.enumerated() where i < seg.segmentCount {
                let lo = Int((fan.min_rpm ?? 0).rounded())
                let hi = Int((fan.max_rpm ?? 0).rounded())
                seg.setToolTip(L("\(lo)–\(hi) об/мин", "\(lo)–\(hi) rpm"), forSegment: i)
            }
            selectorRow.addArrangedSubview(seg)
            let selWrap = NSView()
            selWrap.translatesAutoresizingMaskIntoConstraints = false
            selWrap.addSubview(selectorRow)
            NSLayoutConstraint.activate([
                selectorRow.leadingAnchor.constraint(equalTo: selWrap.leadingAnchor),
                selectorRow.trailingAnchor.constraint(equalTo: selWrap.trailingAnchor),
                selectorRow.topAnchor.constraint(equalTo: selWrap.topAnchor, constant: 2),
                selectorRow.bottomAnchor.constraint(equalTo: selWrap.bottomAnchor, constant: -4),
            ])
            curveStack.addArrangedSubview(selWrap)
        }

        let selected = fans.first(where: { $0.index == fanIndex })
        let lo = selected?.min_rpm ?? 0
        let hi = selected?.max_rpm ?? 6000
        let graph = FanCurveView()
        graph.minRPM = lo
        graph.maxRPM = hi
        graph.points = model.curve(for: fanIndex, minRPM: lo, maxRPM: hi)
        graph.controlTemp = model.controlTemp
        graph.onPointsChanged = { [weak self] newPoints in
            self?.model.setCurve(newPoints, for: fanIndex)
            self?.updateDynamic()
        }
        graph.onActivePointChanged = { [weak self] in
            self?.updateInfoText()
        }
        curveView = graph
        let graphWrap = NSView()
        graphWrap.translatesAutoresizingMaskIntoConstraints = false
        graphWrap.addSubview(graph)
        NSLayoutConstraint.activate([
            graph.leadingAnchor.constraint(equalTo: graphWrap.leadingAnchor, constant: -2),
            graph.trailingAnchor.constraint(equalTo: graphWrap.trailingAnchor, constant: 2),
            graph.topAnchor.constraint(equalTo: graphWrap.topAnchor, constant: 2),
            graph.bottomAnchor.constraint(equalTo: graphWrap.bottomAnchor, constant: -2),
        ])
        curveStack.addArrangedSubview(graphWrap)

        let infoRow = makeStack(.horizontal, spacing: 8, alignment: .firstBaseline)
        let info = makeLabel("", font: UITheme.font(11), color: UITheme.secondaryText)
        info.lineBreakMode = .byTruncatingTail
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        infoLabel = info
        infoRow.addArrangedSubview(info)
        infoRow.addArrangedSubview(makeSpacer())
        let resetCurve = LinkButton(title: L("Сбросить кривую", "Reset curve"), target: self,
                                    action: #selector(resetCurveTapped))
        resetCurve.toolTip = L("Вернуть стандартную кривую для этого вентилятора",
                               "Restore the default curve for this fan")
        infoRow.addArrangedSubview(resetCurve)
        let infoWrap = NSView()
        infoWrap.translatesAutoresizingMaskIntoConstraints = false
        infoWrap.addSubview(infoRow)
        NSLayoutConstraint.activate([
            infoRow.leadingAnchor.constraint(equalTo: infoWrap.leadingAnchor),
            infoRow.trailingAnchor.constraint(equalTo: infoWrap.trailingAnchor),
            infoRow.topAnchor.constraint(equalTo: infoWrap.topAnchor, constant: 2),
            infoRow.bottomAnchor.constraint(equalTo: infoWrap.bottomAnchor),
        ])
        curveStack.addArrangedSubview(infoWrap)

        let curveFooter = makeLabel(L("Перетаскивайте точки: по горизонтали — температура, по вертикали — обороты. "
                                      + "При 95 °C включается максимум; при ошибке записи — авторежим.",
                                      "Drag points: horizontal axis is temperature, vertical axis is fan speed. "
                                      + "At 95 °C fans go to maximum; on a write error they return to automatic mode."),
                                    font: UITheme.font(12.5), alignment: .center, wraps: true)
        let footerWrap = NSView()
        footerWrap.translatesAutoresizingMaskIntoConstraints = false
        footerWrap.addSubview(curveFooter)
        NSLayoutConstraint.activate([
            curveFooter.leadingAnchor.constraint(equalTo: footerWrap.leadingAnchor, constant: 10),
            curveFooter.trailingAnchor.constraint(equalTo: footerWrap.trailingAnchor, constant: -10),
            curveFooter.topAnchor.constraint(equalTo: footerWrap.topAnchor, constant: 8),
            curveFooter.bottomAnchor.constraint(equalTo: footerWrap.bottomAnchor),
        ])
        outer.addArrangedSubview(footerWrap)

        outer.addArrangedSubview(makeSpacer())

        // Нижняя карточка
        let bottomCard = CardView()
        bottomCard.translatesAutoresizingMaskIntoConstraints = false
        let headerIcon = "♨︎"
        _ = headerIcon
        let auto = makeBorderedButton(L("Авто", "Auto"), target: self, action: #selector(autoTapped))
        auto.isEnabled = model.canEnableAuto
        auto.toolTip = model.mode == .auto
            ? L("Автоматический режим SMC уже включён", "SMC automatic mode is already on")
            : L("Вернуть автоматический режим SMC", "Return to SMC automatic mode")
        autoButton = auto
        let maxB = makeBorderedButton(L("Максимум", "Maximum"), target: self, action: #selector(maxTapped))
        maxB.isEnabled = model.canEnableMax
        maxB.toolTip = model.mode == .max
            ? L("Вентиляторы уже работают на максимуме", "Fans are already at maximum speed")
            : L("Включить оба вентилятора на максимальные обороты", "Set both fans to maximum speed")
        maxButton = maxB
        let applyB = makeProminentButton(curveButtonTitle(), target: self, action: #selector(applyCurveTapped))
        applyB.isEnabled = model.canApplyCurve
        applyB.toolTip = model.isCurveApplied
            ? L("Кривая уже применена", "Curve is already applied")
            : L("Применить кривую для обоих вентиляторов", "Apply the curve to both fans")
        applyButton = applyB
        let prog = makeProgressIndicator()
        spinner = prog

        let bottomRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        bottomRow.addArrangedSubview(auto)
        bottomRow.addArrangedSubview(maxB)
        bottomRow.addArrangedSubview(makeSpacer())
        bottomRow.addArrangedSubview(prog)
        bottomRow.addArrangedSubview(applyB)
        let bottomWrap = rowWrap(bottomRow, h: 12, v: 12)
        pinToEdges(bottomWrap, in: bottomCard)
        outer.addArrangedSubview(bottomCard)
        bottomCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
    }

    private func curveButtonTitle() -> String {
        if model.isBusy { return L("Применяем…", "Applying…") }
        if model.isCurveApplied { return L("Кривая применена", "Curve applied") }
        return L("Применить кривую", "Apply curve")
    }

    private func updateInfoText() {
        guard let infoLabel, let graph = curveView else { return }
        if let index = graph.activePoint, index >= 0, index < graph.points.count {
            let p = graph.points[index]
            let t = Int(p.temp.rounded()), r = Int(p.rpm.rounded())
            infoLabel.stringValue = L("Точка \(index + 1): \(t) °C → \(r) об/мин",
                                      "Point \(index + 1): \(t) °C → \(r) rpm")
        } else if let temp = graph.controlTemp {
            let rpm = fanCurveEvaluate(points: graph.points, temp: temp, minRPM: graph.minRPM, maxRPM: graph.maxRPM)
            let t = Int(temp.rounded()), r = Int(rpm.rounded())
            infoLabel.stringValue = L("По кривой при \(t) °C → \(r) об/мин",
                                      "Curve at \(t) °C → \(r) rpm")
        } else {
            infoLabel.stringValue = L("Перетаскивайте точки на графике", "Drag points on the graph")
        }
    }

    private func updateDynamic() {
        guard let st = model.status else { return }
        cpuTempLabel?.stringValue = model.cpuTempText
        gpuTempLabel?.stringValue = model.gpuTempText
        for ref in fanRowRefs {
            guard let fan = st.fans.first(where: { $0.index == ref.index }) else { continue }
            ref.rpmLabel.stringValue = "\(Int(fan.rpm.rounded()))"
            let minText = fan.min_rpm.map { "\(Int($0.rounded()))" } ?? "—"
            let maxText = fan.max_rpm.map { "\(Int($0.rounded()))" } ?? "—"
            let modeCaption: String
            switch model.mode {
            case .auto: modeCaption = L("авто", "auto")
            case .max: modeCaption = L("максимум", "maximum")
            case .curve:
                if let target = fan.target_rpm {
                    let t = Int(target.rounded())
                    modeCaption = L("кривая, цель \(t) об/мин", "curve, target \(t) rpm")
                } else {
                    modeCaption = L("кривая", "curve")
                }
            }
            ref.captionLabel.stringValue = L("\(minText)–\(maxText) об/мин · \(modeCaption)",
                                             "\(minText)–\(maxText) rpm · \(modeCaption)")
        }

        if let graph = curveView {
            let fanIndex = selectedFan
            let lo = model.fans.first(where: { $0.index == fanIndex })?.min_rpm ?? 0
            let hi = model.fans.first(where: { $0.index == fanIndex })?.max_rpm ?? 6000
            graph.minRPM = lo
            graph.maxRPM = hi
            let pts = model.curve(for: fanIndex, minRPM: lo, maxRPM: hi)
            if graph.points != pts {
                graph.points = pts
            }
            if graph.controlTemp != model.controlTemp {
                graph.controlTemp = model.controlTemp
            }
            graph.needsDisplay = true
        }
        updateInfoText()

        if let autoButton {
            autoButton.isEnabled = model.canEnableAuto
        }
        if let maxButton {
            maxButton.isEnabled = model.canEnableMax
        }
        if let applyButton {
            setButtonTitle(applyButton, curveButtonTitle(), prominent: true)
            applyButton.isEnabled = model.canApplyCurve
        }
        if let spinner {
            if model.isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
    }

    @objc private func fanSegmentChanged(_ sender: NSSegmentedControl) {
        let fans = model.fans
        let idx = sender.selectedSegment
        guard idx >= 0, idx < fans.count else { return }
        selectedFanIndex = fans[idx].index
        refresh(forceStructure: true)
    }

    @objc private func resetCurveTapped() {
        model.resetCurve(for: selectedFan)
        refresh(forceStructure: true)
    }

    @objc private func autoTapped() { model.enableAuto() }
    @objc private func maxTapped() { model.enableMax() }
    @objc private func applyCurveTapped() { model.applyCurve() }
}
