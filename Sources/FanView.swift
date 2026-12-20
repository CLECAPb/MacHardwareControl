import SwiftUI
import AppKit

// MARK: - Редактор кривой (график «обороты от температуры»)

@available(macOS 13.0, *)
struct FanCurveEditor: View {
    @Binding var points: [FanCurvePoint]
    let minRPM: Double
    let maxRPM: Double
    let controlTemp: Double?
    let onReset: () -> Void

    @State private var activePoint: Int? = nil
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme

    private let tempMin: Double = 30
    private let tempMax: Double = 100
    private let minGap: Double = 5
    private let graphHeight: CGFloat = 148

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let size = geometry.size
                Canvas { context, canvasSize in
                    draw(in: &context, size: canvasSize)
                }
                .contentShape(Rectangle())
                .gesture(dragGesture(size: size))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(L("График кривой вентилятора", "Fan curve graph")))
                .accessibilityValue(Text(accessibilityPoints))
                .accessibilityHint(Text(L("Перетаскивайте точки: по горизонтали температура, по вертикали обороты",
                                          "Drag points: horizontal is temperature, vertical is fan speed")))
            }
            .frame(height: graphHeight)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(infoText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 8)
                Button(L("Сбросить кривую", "Reset curve")) {
                    onReset()
                }
                .buttonStyle(.link)
                .font(.footnote)
                .help(L("Вернуть стандартную кривую для этого вентилятора",
                        "Restore the default curve for this fan"))
            }
        }
    }

    // MARK: Геометрия

    private func plotRect(_ size: CGSize) -> CGRect {
        let left: CGFloat = 43
        let right: CGFloat = 12
        let top: CGFloat = 6
        let bottom: CGFloat = 21
        return CGRect(
            x: left,
            y: top,
            width: max(size.width - left - right, 10),
            height: max(size.height - top - bottom, 10)
        )
    }

    private func x(forTemp temp: Double, _ rect: CGRect) -> CGFloat {
        let t = (temp - tempMin) / (tempMax - tempMin)
        return rect.minX + CGFloat(min(max(t, 0), 1)) * rect.width
    }

    private func y(forRPM rpm: Double, _ rect: CGRect) -> CGFloat {
        let span = max(maxRPM - minRPM, 1)
        let k = (rpm - minRPM) / span
        return rect.maxY - CGFloat(min(max(k, 0), 1)) * rect.height
    }

    private func temp(forX x: CGFloat, _ rect: CGRect) -> Double {
        let k = Double((x - rect.minX) / max(rect.width, 1))
        return tempMin + min(max(k, 0), 1) * (tempMax - tempMin)
    }

    private func rpm(forY y: CGFloat, _ rect: CGRect) -> Double {
        let k = Double((rect.maxY - y) / max(rect.height, 1))
        return minRPM + min(max(k, 0), 1) * (maxRPM - minRPM)
    }

    // MARK: Отрисовка

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let rect = plotRect(size)
        let accent = Color.accentColor
        let separator = Color(nsColor: .separatorColor)
        let secondary = Color(nsColor: .secondaryLabelColor)

        // Фон области графика
        let backgroundPath = Path(roundedRect: rect, cornerRadius: 6)
        context.fill(backgroundPath, with: .color(Color.primary.opacity(0.025)))

        // Горизонтальная сетка и подписи оборотов
        let fractions: [Double] = [0, 1.0 / 3.0, 2.0 / 3.0, 1.0]
        for fraction in fractions {
            let rpmValue = minRPM + fraction * (maxRPM - minRPM)
            let py = y(forRPM: rpmValue, rect)
            var line = Path()
            line.move(to: CGPoint(x: rect.minX, y: py))
            line.addLine(to: CGPoint(x: rect.maxX, y: py))
            context.stroke(line, with: .color(separator.opacity(0.55)), lineWidth: 0.6)

            let label = Text("\(Int(rpmValue.rounded()))")
                .font(.system(size: 9.5))
                .foregroundColor(secondary)
            context.draw(label, at: CGPoint(x: rect.minX - 6, y: py), anchor: .trailing)
        }

        // Вертикальная сетка и подписи температуры
        let tempTicks: [Double] = [40, 60, 80, 100]
        for tick in tempTicks {
            let px = x(forTemp: tick, rect)
            var line = Path()
            line.move(to: CGPoint(x: px, y: rect.minY))
            line.addLine(to: CGPoint(x: px, y: rect.maxY))
            context.stroke(line, with: .color(separator.opacity(0.55)), lineWidth: 0.6)

            let label = Text("\(Int(tick))°")
                .font(.system(size: 9.5))
                .foregroundColor(secondary)
            let anchor: UnitPoint = (tick == tempTicks.last) ? .topTrailing : .top
            context.draw(label, at: CGPoint(x: px, y: rect.maxY + 5), anchor: anchor)
        }

        // Кривая: горизонтальные продолжения до краёв области + точки
        let curvePoints: [CGPoint] = {
            guard let first = points.first, let last = points.last, points.count >= 2 else {
                return []
            }
            var result: [CGPoint] = []
            result.append(CGPoint(x: rect.minX, y: y(forRPM: min(max(first.rpm, minRPM), maxRPM), rect)))
            for point in points {
                result.append(CGPoint(x: x(forTemp: point.temp, rect), y: y(forRPM: point.rpm, rect)))
            }
            result.append(CGPoint(x: rect.maxX, y: y(forRPM: min(max(last.rpm, minRPM), maxRPM), rect)))
            return result
        }()

        if curvePoints.count >= 2 {
            // Заливка под кривой
            var area = Path()
            area.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            for point in curvePoints {
                area.addLine(to: point)
            }
            area.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [accent.opacity(colorScheme == .dark ? 0.28 : 0.18), accent.opacity(0.02)]),
                    startPoint: CGPoint(x: rect.midX, y: rect.minY),
                    endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                )
            )

            // Линия кривой
            var line = Path()
            line.move(to: curvePoints[0])
            for point in curvePoints.dropFirst() {
                line.addLine(to: point)
            }
            context.stroke(
                line,
                with: .color(accent),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
            )
        }

        // Рамка области графика
        context.stroke(backgroundPath, with: .color(separator.opacity(0.8)), lineWidth: 1)

        // Текущая температура: вертикальная линия и точка на кривой
        if let temp = controlTemp {
            let clamped = min(max(temp, tempMin), tempMax)
            let px = x(forTemp: clamped, rect)
            var marker = Path()
            marker.move(to: CGPoint(x: px, y: rect.minY))
            marker.addLine(to: CGPoint(x: px, y: rect.maxY))
            context.stroke(
                marker,
                with: .color(Color.primary.opacity(0.28)),
                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
            )

            let currentRPM = fanCurveEvaluate(points: points, temp: temp, minRPM: minRPM, maxRPM: maxRPM)
            let py = y(forRPM: currentRPM, rect)
            let dotRect = CGRect(x: px - 4.5, y: py - 4.5, width: 9, height: 9)
            context.fill(Path(ellipseIn: dotRect), with: .color(Color(nsColor: .systemGreen)))
            context.stroke(Path(ellipseIn: dotRect), with: .color(Color.white), lineWidth: 1.5)
        }

        // Точки кривой
        for (index, point) in points.enumerated() {
            let center = CGPoint(x: x(forTemp: point.temp, rect), y: y(forRPM: point.rpm, rect))
            let isActive = activePoint == index
            let radius: CGFloat = isActive ? 8 : 6.5
            if isActive {
                let ringRect = CGRect(x: center.x - 12, y: center.y - 12, width: 24, height: 24)
                context.stroke(
                    Path(ellipseIn: ringRect),
                    with: .color(accent.opacity(0.35)),
                    lineWidth: 2
                )
            }
            let circleRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: circleRect), with: .color(accent))
            context.stroke(Path(ellipseIn: circleRect), with: .color(Color.white), lineWidth: 2)
        }
    }

    // MARK: Перетаскивание

    private func dragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let rect = plotRect(size)
                var index = activePoint
                if index == nil {
                    var bestIndex: Int?
                    var bestDistance: CGFloat = 28
                    for (i, point) in points.enumerated() {
                        let center = CGPoint(x: x(forTemp: point.temp, rect), y: y(forRPM: point.rpm, rect))
                        let distance = hypot(center.x - value.startLocation.x, center.y - value.startLocation.y)
                        if distance <= bestDistance {
                            bestDistance = distance
                            bestIndex = i
                        }
                    }
                    index = bestIndex ?? -1
                    activePoint = index
                }
                guard let current = index, current >= 0, current < points.count else { return }

                let lower = current == 0 ? tempMin : points[current - 1].temp + minGap
                let upper = current == points.count - 1 ? tempMax : points[current + 1].temp - minGap
                var newTemp = temp(forX: value.location.x, rect)
                newTemp = min(max(newTemp, lower), upper)
                newTemp = min(max(newTemp.rounded(), lower), upper)

                var newRPM = rpm(forY: value.location.y, rect)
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
                }
            }
            .onEnded { _ in
                activePoint = nil
            }
    }

    // MARK: Подписи

    private var infoText: String {
        if let index = activePoint, index >= 0, index < points.count {
            let point = points[index]
            let t = Int(point.temp.rounded())
            let r = Int(point.rpm.rounded())
            return L("Точка \(index + 1): \(t) °C → \(r) об/мин",
                     "Point \(index + 1): \(t) °C → \(r) rpm")
        }
        if let temp = controlTemp {
            let rpm = fanCurveEvaluate(points: points, temp: temp, minRPM: minRPM, maxRPM: maxRPM)
            let t = Int(temp.rounded())
            let r = Int(rpm.rounded())
            return L("По кривой при \(t) °C → \(r) об/мин",
                     "Curve at \(t) °C → \(r) rpm")
        }
        return L("Перетаскивайте точки на графике", "Drag points on the graph")
    }

    private var accessibilityPoints: String {
        points.map { point in
            let t = Int(point.temp.rounded())
            let r = Int(point.rpm.rounded())
            return L("\(t) градусов — \(r) оборотов", "\(t) °C — \(r) rpm")
        }
        .joined(separator: ", ")
    }
}

// MARK: - Вкладка «Вентиляторы»

@available(macOS 13.0, *)
struct FanView: View {
    @ObservedObject var model: FanModel
    var isActive: Bool = true
    @ObservedObject private var language = LanguageManager.shared

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedFanIndex: Int = 0

    private let windowWidth = AppLayout.windowWidth
    private let formHeight = AppLayout.fanContentHeight

    var body: some View {
        Group {
            if let st = model.status {
                if model.fans.isEmpty {
                    noFansView
                } else {
                    mainForm(st)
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
        .onAppear {
            model.start()
        }
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            Text(L("Читаем состояние вентиляторов…", "Reading fan state…"))
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .frame(width: windowWidth, height: formHeight)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var noFansView: some View {
        VStack(spacing: 12) {
            Image(systemName: "fanblades")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.secondary)
            Text(L("Управляемые вентиляторы не найдены", "No controllable fans found"))
                .font(.title3.weight(.semibold))
            Text(L("На этом Mac нет доступных через AppleSMC вентиляторов с поддержкой управления.",
                   "This Mac has no fans exposed via AppleSMC with speed control support."))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(24)
        .frame(width: windowWidth, height: formHeight)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func mainForm(_ st: GpuStatus) -> some View {
        let fans = model.fans
        let fanIndex = fans.contains(where: { $0.index == selectedFanIndex }) ? selectedFanIndex : (fans.first?.index ?? 0)
        let selectedFan = fans.first(where: { $0.index == fanIndex })
        let minRPM = selectedFan?.min_rpm ?? 0
        let maxRPM = selectedFan?.max_rpm ?? 6000
        let curveBinding = Binding<[FanCurvePoint]>(
            get: { model.curve(for: fanIndex, minRPM: minRPM, maxRPM: maxRPM) },
            set: { model.setCurve($0, for: fanIndex) }
        )

        return Form {
            Section {
                LabeledContent {
                    Text(model.cpuTempText)
                        .monospacedDigit()
                } label: {
                    Text(L("Температура CPU", "CPU temperature"))
                }
                LabeledContent {
                    Text(model.gpuTempText)
                        .monospacedDigit()
                } label: {
                    Text(L("Температура GPU", "GPU temperature"))
                }
                ForEach(fans) { fan in
                    fanStatusRow(fan)
                }
            } header: {
                Text(L("Вентиляторы", "Fans"))
            }

            Section {
                if fans.count > 1 {
                    HStack(spacing: 12) {
                        Text(L("Кривая для", "Curve for"))
                        Spacer(minLength: 8)
                        NativeSegmentedControl(
                            labels: fans.map { L("Вентилятор \($0.index + 1)", "Fan \($0.index + 1)") },
                            tooltips: fans.map {
                                let lo = Int(($0.min_rpm ?? 0).rounded())
                                let hi = Int(($0.max_rpm ?? 0).rounded())
                                return L("\(lo)–\(hi) об/мин", "\(lo)–\(hi) rpm")
                            },
                            selectedIndex: fans.firstIndex(where: { $0.index == fanIndex }),
                            enabled: true
                        ) { index in
                            guard index >= 0, index < fans.count else { return }
                            selectedFanIndex = fans[index].index
                        }
                        .fixedSize()
                    }
                }

                FanCurveEditor(
                    points: curveBinding,
                    minRPM: minRPM,
                    maxRPM: maxRPM,
                    controlTemp: model.controlTemp,
                    onReset: { model.resetCurve(for: fanIndex) }
                )
                .id(fanIndex)
                .padding(.vertical, 4)
            } header: {
                Text(L("Кривая вентиляторов", "Fan curve"))
            } footer: {
                Text(L("Перетаскивайте точки: по горизонтали — температура, по вертикали — обороты. "
                       + "При 95 °C включается максимум; при ошибке записи — авторежим.",
                       "Drag points: horizontal axis is temperature, vertical axis is fan speed. "
                       + "At 95 °C fans go to maximum; on a write error they return to automatic mode."))
            }

            Section {
                HStack(spacing: 8) {
                    Button {
                        model.enableAuto()
                    } label: {
                        Text(L("Авто", "Auto"))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!model.canEnableAuto)
                    .help(model.mode == .auto
                          ? L("Автоматический режим SMC уже включён", "SMC automatic mode is already on")
                          : L("Вернуть автоматический режим SMC", "Return to SMC automatic mode"))

                    Button {
                        model.enableMax()
                    } label: {
                        Label(L("Максимум", "Maximum"), systemImage: "fanblades.fill")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!model.canEnableMax)
                    .help(model.mode == .max
                          ? L("Вентиляторы уже работают на максимуме", "Fans are already at maximum speed")
                          : L("Включить оба вентилятора на максимальные обороты", "Set both fans to maximum speed"))

                    Spacer(minLength: 8)

                    Button {
                        model.applyCurve()
                    } label: {
                        curveButtonLabel()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .applyDefaultShortcut(isActive)
                    .disabled(!model.canApplyCurve)
                    .help(model.isCurveApplied
                          ? L("Кривая уже применена", "Curve is already applied")
                          : L("Применить кривую для обоих вентиляторов", "Apply the curve to both fans"))
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.isBusy)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.mode)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.isCurveApplied)
            }
        }
        .formStyle(.grouped)
        .frame(width: windowWidth, height: formHeight)
    }

    private func fanStatusRow(_ fan: GpuFanInfo) -> some View {
        let minText = fan.min_rpm.map { "\(Int($0.rounded()))" } ?? "—"
        let maxText = fan.max_rpm.map { "\(Int($0.rounded()))" } ?? "—"
        let modeCaption: String
        switch model.mode {
        case .auto:
            modeCaption = L("авто", "auto")
        case .max:
            modeCaption = L("максимум", "maximum")
        case .curve:
            if let target = fan.target_rpm {
                let t = Int(target.rounded())
                modeCaption = L("кривая, цель \(t) об/мин", "curve, target \(t) rpm")
            } else {
                modeCaption = L("кривая", "curve")
            }
        }

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Вентилятор \(fan.index + 1)", "Fan \(fan.index + 1)"))
                    .font(.body.weight(.medium))
                Text(L("\(minText)–\(maxText) об/мин · \(modeCaption)",
                       "\(minText)–\(maxText) rpm · \(modeCaption)"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(Int(fan.rpm.rounded()))")
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text(L("об/мин", "rpm"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func curveButtonLabel() -> some View {
        if model.isBusy {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(L("Применяем…", "Applying…"))
            }
        } else if model.isCurveApplied {
            Text(L("Кривая применена", "Curve applied"))
        } else {
            Text(L("Применить кривую", "Apply curve"))
        }
    }
}
