import Foundation
import AppKit
import Combine

// MARK: - Кривая вентилятора

struct FanCurvePoint: Codable, Equatable {
    var temp: Double
    var rpm: Double
}

enum FanControlMode: String {
    case auto
    case curve
    case max
}

/// Линейная интерполяция кривой + защита: при температуре >= 95 °C — максимум.
func fanCurveEvaluate(points: [FanCurvePoint], temp: Double, minRPM: Double, maxRPM: Double) -> Double {
    guard let first = points.first, let last = points.last, points.count >= 2 else {
        return maxRPM
    }
    var rpm: Double
    if temp <= first.temp {
        rpm = first.rpm
    } else if temp >= last.temp {
        rpm = last.rpm
    } else {
        var index = 0
        while index < points.count - 2 && temp > points[index + 1].temp {
            index += 1
        }
        let a = points[index]
        let b = points[index + 1]
        let dt = b.temp - a.temp
        let k = dt > 0 ? (temp - a.temp) / dt : 0
        rpm = a.rpm + (b.rpm - a.rpm) * k
    }
    if temp >= 95.0 {
        rpm = maxRPM
    }
    return min(max(rpm, minRPM), maxRPM)
}

func fanCurveToken(_ points: [FanCurvePoint]) -> String {
    points.map { "\(Int($0.temp.rounded())):\(Int($0.rpm.rounded()))" }.joined(separator: ",")
}

// MARK: - Модель вентиляторов

@MainActor
final class FanModel: ObservableObject {
    @Published private(set) var status: GpuStatus?
    @Published private(set) var mode: FanControlMode = .auto
    @Published private(set) var isBusy = false
    @Published var alertInfo: AlertInfo?
    @Published private(set) var curves: [Int: [FanCurvePoint]] = [:]
    @Published private(set) var appliedCurveSignature: String?

    private let gpuctlURL: URL?
    private let fanctlURL: URL?
    private let refreshQueue = DispatchQueue(label: "local.yadra.fan.refresh", qos: .utility)
    private var refreshTimer: Timer?
    private var refreshInFlight = false
    private var wakeObserver: NSObjectProtocol?
    private var mismatchCount = 0
    private var lastAlertMode: FanControlMode?
    /// Временная root-сессия fanctl serve для режима «пароль при каждом изменении».
    private var session: PrivilegedSession?
    /// Сессии, которые мы закрыли намеренно (не показывать алерт при их завершении).
    private var intentionallyClosedSessions = Set<ObjectIdentifier>()

    private static let defaultsKey = "fanCurvesV1"

    init() {
        gpuctlURL = Bundle.main.url(forResource: "gpuctl", withExtension: nil)
        fanctlURL = Bundle.main.url(forResource: "fanctl", withExtension: nil)
        loadCurves()
        syncCurvesFromDaemonIfNeeded()
    }

    deinit {
        refreshTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: Lifecycle

    func start() {
        guard refreshTimer == nil else { return }
        refresh()

        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    // MARK: Derived state

    var fans: [GpuFanInfo] {
        (status?.fans ?? []).sorted { $0.index < $1.index }
    }

    var controlTemp: Double? {
        status?.temps.control_c ?? status?.temps.cpu_c ?? status?.temps.gpu_c
    }

    var temperatureText: String {
        if let temp = controlTemp {
            return "\(Int(temp.rounded())) °C"
        }
        return "—"
    }

    var cpuTempText: String {
        if let temp = status?.temps.cpu_c {
            return "\(Int(temp.rounded())) °C"
        }
        return "—"
    }

    var gpuTempText: String {
        if let temp = status?.temps.gpu_c {
            return "\(Int(temp.rounded())) °C"
        }
        return "—"
    }

    var cpuTempCompact: String? {
        guard let temp = status?.temps.cpu_c else { return nil }
        return "\(Int(temp.rounded()))°"
    }

    var gpuTempCompact: String? {
        guard let temp = status?.temps.gpu_c else { return nil }
        return "\(Int(temp.rounded()))°"
    }

    var maxFanRPM: Int? {
        let values = fans.map { Int($0.rpm.rounded()) }
        return values.max()
    }

    var modeTitle: String {
        switch mode {
        case .auto: return L("Авто", "Auto")
        case .curve: return L("Ручной", "Manual")
        case .max: return L("Максимум", "Maximum")
        }
    }

    var currentCurveSignature: String {
        guard let st = status, !st.fans.isEmpty else { return "" }
        let sorted = st.fans.sorted { $0.index < $1.index }
        return sorted.map { fan in
            let lo = fan.min_rpm ?? 0
            let hi = fan.max_rpm ?? 6000
            return fanCurveToken(curve(for: fan.index, minRPM: lo, maxRPM: hi))
        }.joined(separator: " ")
    }

    var isCurveApplied: Bool {
        guard mode == .curve, let signature = appliedCurveSignature else { return false }
        return signature == currentCurveSignature
    }

    var canEnableAuto: Bool {
        status != nil && !isBusy && mode != .auto
    }

    var canEnableMax: Bool {
        status != nil && !isBusy && mode != .max
    }

    var canApplyCurve: Bool {
        status != nil && !isBusy && !fans.isEmpty && !isCurveApplied
    }

    // MARK: Curves

    func defaultCurve(minRPM: Double, maxRPM: Double) -> [FanCurvePoint] {
        func clampRPM(_ value: Double) -> Double {
            let rounded = (value / 10).rounded() * 10
            return min(max(rounded, minRPM), maxRPM)
        }
        return [
            FanCurvePoint(temp: 40, rpm: minRPM),
            FanCurvePoint(temp: 60, rpm: clampRPM(minRPM + 0.15 * (maxRPM - minRPM))),
            FanCurvePoint(temp: 75, rpm: clampRPM(minRPM + 0.45 * (maxRPM - minRPM))),
            FanCurvePoint(temp: 88, rpm: maxRPM),
        ]
    }

    func curve(for fanIndex: Int, minRPM: Double, maxRPM: Double) -> [FanCurvePoint] {
        if let points = curves[fanIndex], points.count >= 2 {
            return points
        }
        return defaultCurve(minRPM: minRPM, maxRPM: maxRPM)
    }

    func setCurve(_ points: [FanCurvePoint], for fanIndex: Int) {
        curves[fanIndex] = points
        saveCurves()
    }

    func resetCurve(for fanIndex: Int) {
        guard let fan = fans.first(where: { $0.index == fanIndex }) else { return }
        let lo = fan.min_rpm ?? 0
        let hi = fan.max_rpm ?? 6000
        curves[fanIndex] = defaultCurve(minRPM: lo, maxRPM: hi)
        saveCurves()
    }

    private func ensureDefaultCurves(for fans: [GpuFanInfo]) {
        var changed = false
        for fan in fans {
            let lo = fan.min_rpm ?? 0
            let hi = fan.max_rpm ?? 6000
            if curves[fan.index] == nil || (curves[fan.index]?.count ?? 0) < 2 {
                curves[fan.index] = defaultCurve(minRPM: lo, maxRPM: hi)
                changed = true
            }
        }
        if changed {
            saveCurves()
        }
    }

    private func loadCurves() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let raw = try? JSONDecoder().decode([String: [FanCurvePoint]].self, from: data) else {
            return
        }
        var result: [Int: [FanCurvePoint]] = [:]
        for (key, value) in raw {
            if let index = Int(key), value.count >= 2 {
                result[index] = value.sorted { $0.temp < $1.temp }
            }
        }
        curves = result
    }

    private func saveCurves() {
        let raw = Dictionary(uniqueKeysWithValues: curves.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    // MARK: Daemon state

    func currentStateForDaemon() -> (mode: String, curves: [Int: [FanCurvePoint]]) {
        var result: [Int: [FanCurvePoint]] = [:]
        for fan in fans {
            let lo = fan.min_rpm ?? 0
            let hi = fan.max_rpm ?? 6000
            result[fan.index] = curve(for: fan.index, minRPM: lo, maxRPM: hi)
        }
        if result.isEmpty {
            result = curves
        }
        return (mode.rawValue, result)
    }

    /// Кривые, сохранённые помощником в state.conf, имеют приоритет:
    /// они переживают переустановку/очистку UserDefaults.
    private func syncCurvesFromDaemonIfNeeded() {
        guard LaunchManager.shared.accessMode == .helper, LaunchManager.shared.helperInstalled else { return }
        let state = YadraStateStore.shared.read()
        guard !state.fanCurves.isEmpty else { return }
        var changed = false
        for (index, points) in state.fanCurves where points.count >= 2 {
            if curves[index] != points {
                curves[index] = points
                changed = true
            }
        }
        if changed {
            saveCurves()
        }
    }

    private func persistStateToDaemon(mode newMode: FanControlMode) {
        let state = currentStateForDaemon()
        YadraStateStore.shared.updateFan(mode: newMode.rawValue, curves: state.curves)
    }

    private func pulseDaemonBusy() {
        isBusy = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.isBusy = false
            self.refresh()
        }
    }

    // MARK: Смена режима доступа

    /// Перед переходом в режим «Дать доступ программе»: закрываем временную
    /// root-сессию вентиляторов (fanctl вернёт авторежим), дальше ими управляет yadrad.
    func prepareForHelperAccess() {
        retireCurrentSession(sendAuto: true)
        mode = .auto
        appliedCurveSignature = nil
        mismatchCount = 0
        lastAlertMode = nil
        isBusy = false
    }

    /// После удаления помощника (режим «Спрашивать пароль»): помощник уже
    /// вернул вентиляторы в авторежим, синхронизируем отображение.
    func prepareForPasswordAccess() {
        retireCurrentSession(sendAuto: true)
        mode = .auto
        appliedCurveSignature = nil
        mismatchCount = 0
        lastAlertMode = nil
        isBusy = false
    }

    // MARK: Actions

    func enableAuto() {
        guard !isBusy, status != nil, mode != .auto else { return }
        if LaunchManager.shared.accessMode == .helper {
            if LaunchManager.shared.helperInstalled {
                mode = .auto
                appliedCurveSignature = nil
                mismatchCount = 0
                lastAlertMode = nil
                persistStateToDaemon(mode: .auto)
                pulseDaemonBusy()
            } else {
                requestHelperThen { [weak self] in
                    self?.enableAuto()
                }
            }
            return
        }

        // Режим пароля: возвращаем штатный авторежим SMC и закрываем сессию.
        retireCurrentSession(sendAuto: true)
        mode = .auto
        appliedCurveSignature = nil
        mismatchCount = 0
        lastAlertMode = nil
        refresh()
    }

    func enableMax() {
        guard canEnableMax else { return }
        if LaunchManager.shared.accessMode == .helper {
            if LaunchManager.shared.helperInstalled {
                applyViaDaemon(mode: .max, signature: nil)
            } else {
                requestHelperThen { [weak self] in
                    self?.enableMax()
                }
            }
            return
        }
        startPasswordSession(newMode: .max, command: "MAX", signature: nil)
    }

    func applyCurve() {
        guard canApplyCurve else { return }
        let sortedFans = fans
        guard !sortedFans.isEmpty else { return }
        let tokens = sortedFans.map { fan -> String in
            let lo = fan.min_rpm ?? 0
            let hi = fan.max_rpm ?? 6000
            return fanCurveToken(curve(for: fan.index, minRPM: lo, maxRPM: hi))
        }
        let signature = tokens.joined(separator: " ")
        if LaunchManager.shared.accessMode == .helper {
            if LaunchManager.shared.helperInstalled {
                applyViaDaemon(mode: .curve, signature: signature)
            } else {
                requestHelperThen { [weak self] in
                    self?.applyCurve()
                }
            }
            return
        }
        startPasswordSession(newMode: .curve, command: "CURVE " + signature, signature: signature)
    }

    private func applyViaDaemon(mode newMode: FanControlMode, signature: String?) {
        mode = newMode
        appliedCurveSignature = (newMode == .curve) ? signature : nil
        mismatchCount = 0
        lastAlertMode = nil
        persistStateToDaemon(mode: newMode)
        pulseDaemonBusy()
    }

    /// Первое действие с вентиляторами: один запрос пароля на установку
    /// фонового помощника, затем действие повторяется уже через него.
    private func requestHelperThen(_ retry: @escaping () -> Void) {
        guard !isBusy else { return }
        isBusy = true
        alertInfo = nil
        LaunchManager.shared.installHelperIfNeeded { [weak self] success, canceled, message in
            guard let self else { return }
            self.isBusy = false
            if success {
                retry()
            } else {
                self.alertInfo = AlertInfo(
                    title: canceled ? L("Авторизация отменена", "Authorization canceled")
                                    : L("Не удалось установить фоновый помощник", "Couldn’t install the background helper"),
                    message: message ?? L("Неизвестная ошибка.", "Unknown error.")
                )
            }
        }
    }

    // MARK: Временная root-сессия fanctl (режим «пароль при каждом изменении»)

    private func retireCurrentSession(sendAuto: Bool) {
        guard let current = session else { return }
        intentionallyClosedSessions.insert(ObjectIdentifier(current))
        if sendAuto {
            _ = current.send("AUTO")
        }
        current.shutdown()
        session = nil
    }

    private func startPasswordSession(newMode: FanControlMode, command: String, signature: String?) {
        guard !isBusy else { return }
        guard let fanctlURL else {
            alertInfo = AlertInfo(
                title: L("Не удалось управлять вентиляторами", "Couldn’t control the fans"),
                message: L("В приложении не найден компонент fanctl.", "The bundled fanctl component is missing.")
            )
            return
        }
        isBusy = true
        alertInfo = nil
        // Каждое изменение режима вентиляторов в режиме пароля — новая сессия.
        retireCurrentSession(sendAuto: true)
        mode = .auto
        appliedCurveSignature = nil
        mismatchCount = 0
        lastAlertMode = nil

        let sourcePath = fanctlURL.path
        let prompt = L("«Hardware Control» хочет управлять вентиляторами. Введите пароль администратора, чтобы продолжить.",
                       "Hardware Control wants to control the fans. Enter your administrator password to continue.")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var stagedPath = ""
            var stageError: String?
            do {
                stagedPath = try PrivilegedRunner.stageHelper(named: "fanctl", from: sourcePath)
            } catch {
                stageError = L("Не удалось подготовить помощник: ", "Couldn’t prepare the helper: ") + error.localizedDescription
            }

            var newSession: PrivilegedSession?
            var openError: String?
            if stageError == nil {
                do {
                    newSession = try PrivilegedSession(toolPath: stagedPath, args: ["serve"], prompt: prompt)
                } catch {
                    openError = error.localizedDescription
                }
            }

            var sendOK = false
            if let newSession {
                sendOK = newSession.send(command)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if let stageError {
                    self.alertInfo = AlertInfo(
                        title: L("Ошибка подготовки", "Preparation error"),
                        message: stageError
                    )
                    return
                }
                if let openError {
                    let canceled = PrivilegedRunner.isCanceled(openError)
                    self.alertInfo = AlertInfo(
                        title: canceled ? L("Авторизация отменена", "Authorization canceled")
                                        : L("Не удалось включить управление вентиляторами",
                                            "Couldn’t enable fan control"),
                        message: openError
                    )
                    return
                }
                guard let newSession else { return }
                if sendOK {
                    self.attach(session: newSession)
                    self.mode = newMode
                    self.appliedCurveSignature = (newMode == .curve) ? signature : nil
                    self.mismatchCount = 0
                    self.lastAlertMode = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.refresh()
                    }
                } else {
                    newSession.shutdown()
                    newSession.freeAfterReaderEnded()
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось управлять вентиляторами", "Couldn’t control the fans"),
                        message: L("Не удалось отправить команду помощнику.",
                                   "Couldn’t send the command to the helper.")
                    )
                }
            }
        }
    }

    private func attach(session newSession: PrivilegedSession) {
        session = newSession
        newSession.startReading(
            onLine: { [weak self] line in
                Task { @MainActor in
                    self?.handleSessionLine(line)
                }
            },
            onEnd: { [weak self, weak newSession] in
                Task { @MainActor in
                    guard let self, let newSession else { return }
                    self.handleSessionEnded(newSession)
                }
            }
        )
    }

    private func handleSessionLine(_ line: String) {
        guard line.hasPrefix("ERR") else { return }
        let raw = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        let message: String
        switch raw {
        case "не удалось установить максимальные обороты":
            message = L(raw, "Couldn’t set maximum fan speed.")
        case "некорректная кривая":
            message = L(raw, "Invalid curve.")
        case "недостаточно кривых для вентиляторов":
            message = L(raw, "Not enough curves for the fans.")
        case "не удалось применить кривую":
            message = L(raw, "Couldn’t apply the curve.")
        case "неизвестная команда":
            message = L(raw, "Unknown command.")
        case "не удалось обновить обороты вентиляторов":
            message = L(raw, "Couldn’t update fan speed.")
        default:
            message = raw.isEmpty
                ? L("Помощник не смог применить настройки вентиляторов.",
                    "The helper couldn’t apply the fan settings.")
                : raw
        }
        mode = .auto
        appliedCurveSignature = nil
        mismatchCount = 0
        retireCurrentSession(sendAuto: false)
        alertInfo = AlertInfo(
            title: L("Ошибка управления вентиляторами", "Fan control error"),
            message: message
        )
    }

    private func handleSessionEnded(_ ended: PrivilegedSession) {
        ended.freeAfterReaderEnded()
        if session === ended {
            session = nil
        }
        if intentionallyClosedSessions.remove(ObjectIdentifier(ended)) != nil {
            return
        }
        if session != nil {
            return
        }
        let wasActive = mode != .auto
        mode = .auto
        appliedCurveSignature = nil
        mismatchCount = 0
        if wasActive && !isBusy {
            alertInfo = AlertInfo(
                title: L("Управление вентиляторами остановлено", "Fan control stopped"),
                message: L("Связь с помощником потеряна — вентиляторы возвращены в автоматический режим.",
                           "Connection to the helper was lost — fans returned to automatic mode.")
            )
        }
    }

    // MARK: Refresh

    func refresh() {
        guard !refreshInFlight, let gpuctlURL else { return }
        refreshInFlight = true
        let path = gpuctlURL.path

        refreshQueue.async { [weak self] in
            let (_, output) = FanModel.runProcess(path: path, args: ["status", "--json"])
            let decoded = try? JSONDecoder().decode(GpuStatus.self, from: Data(output.utf8))

            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                guard let st = decoded else { return }
                self.status = st
                self.ensureDefaultCurves(for: st.fans)
                self.syncModeFromActualStatus(st)
            }
        }
    }

    /// Сверяет отображаемый режим с фактическим состоянием SMC:
    /// после перезагрузки с выключенным восстановлением настройки не применяются,
    /// поэтому ориентируемся на то, действительно ли вентиляторы в принудительном режиме.
    private func syncModeFromActualStatus(_ st: GpuStatus) {
        let usesHelper = LaunchManager.shared.accessMode == .helper && LaunchManager.shared.helperInstalled
        guard usesHelper else {
            // Режим пароля: режим задаётся действиями пользователя и живёт,
            // пока открыта временная root-сессия fanctl.
            if session == nil && mode != .auto {
                mode = .auto
                appliedCurveSignature = nil
            }
            mismatchCount = 0
            return
        }
        guard !isBusy else { return }
        let anyForced = st.fans.contains { $0.mode == "forced" }
        if anyForced {
            mismatchCount = 0
            lastAlertMode = nil
            if mode == .auto {
                let state = YadraStateStore.shared.read()
                if state.fanMode == "curve" {
                    mode = .curve
                    appliedCurveSignature = currentCurveSignature
                } else {
                    mode = .max
                    appliedCurveSignature = nil
                }
            }
        } else if mode != .auto {
            mismatchCount += 1
            if mismatchCount >= 3 {
                let wasMode = mode
                mode = .auto
                appliedCurveSignature = nil
                mismatchCount = 0
                if lastAlertMode != wasMode {
                    lastAlertMode = wasMode
                    alertInfo = AlertInfo(
                        title: L("Вентиляторы перешли в авторежим", "Fans switched to automatic mode"),
                        message: L("SMC не подтвердил принудительный режим — возможно, управление было сброшено системой.",
                                   "SMC did not confirm forced mode — the control may have been reset by the system.")
                    )
                }
            }
        } else {
            mismatchCount = 0
        }
    }

    nonisolated private static func runProcess(path: String, args: [String]) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return (-1, "")
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
