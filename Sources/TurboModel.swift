import AppKit
import Combine
import Foundation
import IOKit.ps

// MARK: - Модели данных Turbo Boost

struct TurboStatus: Decodable, Equatable, Sendable {
    let supported: Bool
    let known: Bool
    let kext_loaded: Bool
    let turbo_enabled: Bool?
    let kext_installed: Bool
    let base_mhz: Int
    let max_mhz: Int
    let arm: Bool
}

private struct TurboApplyResponse: Decodable, Sendable {
    let ok: Bool
    let error: String?
    let error_code: String?
    let detail: String?
    let status: TurboStatus?
}

struct TurboAppRule: Codable, Equatable, Identifiable {
    let bundleID: String
    var name: String
    /// "disable" — выключить Turbo Boost при запуске приложения, "enable" — включить.
    var action: String

    var id: String { bundleID }
}

// MARK: - Модель Turbo Boost и автоматизации

@MainActor
final class TurboModel: NSObject, ObservableObject {
    static let shared = TurboModel()

    // Ключи UserDefaults
    private enum Keys {
        static let desired = "turboDesiredV1"
        static let applyOnLaunch = "turboApplyOnLaunchV1"
        static let disableOnBattery = "turboDisableOnBatteryV1"
        static let lowBatteryEnabled = "turboLowBatteryEnabledV1"
        static let lowBatteryThreshold = "turboLowBatteryThresholdV1"
        static let highTempEnabled = "turboHighTempEnabledV1"
        static let highTempThreshold = "turboHighTempThresholdV1"
        static let highFanEnabled = "turboHighFanEnabledV1"
        static let highFanThreshold = "turboHighFanThresholdV1"
        static let appRules = "turboAppRulesV1"
    }

    // Состояние Turbo Boost
    @Published private(set) var status: TurboStatus?
    @Published private(set) var isBusy = false
    @Published private(set) var lastError: String?
    @Published var alertInfo: AlertInfo?
    @Published private(set) var forcedOffReasons: [String] = []
    @Published private(set) var cpuTempC: Double?
    @Published private(set) var maxFanRPM: Int?
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var onBattery = false
    @Published private(set) var autoRulesActive = false

    // Пользовательское желаемое состояние Turbo Boost (true — включён)
    @Published private(set) var desiredEnabled: Bool

    // Настройки автоматизации
    @Published var applyOnLaunch: Bool { didSet { saveSetting(Keys.applyOnLaunch, applyOnLaunch); scheduleEvaluation() } }
    @Published var disableOnBattery: Bool { didSet { saveSetting(Keys.disableOnBattery, disableOnBattery); scheduleEvaluation() } }
    @Published var lowBatteryEnabled: Bool { didSet { saveSetting(Keys.lowBatteryEnabled, lowBatteryEnabled); scheduleEvaluation() } }
    @Published var lowBatteryThreshold: Int {
        didSet {
            let clamped = max(5, min(95, lowBatteryThreshold))
            if clamped != lowBatteryThreshold { lowBatteryThreshold = clamped; return }
            saveSetting(Keys.lowBatteryThreshold, clamped)
            scheduleEvaluation()
        }
    }
    @Published var highTempEnabled: Bool { didSet { saveSetting(Keys.highTempEnabled, highTempEnabled); scheduleEvaluation() } }
    @Published var highTempThreshold: Int {
        didSet {
            let clamped = max(45, min(105, highTempThreshold))
            if clamped != highTempThreshold { highTempThreshold = clamped; return }
            saveSetting(Keys.highTempThreshold, clamped)
            scheduleEvaluation()
        }
    }
    @Published var highFanEnabled: Bool { didSet { saveSetting(Keys.highFanEnabled, highFanEnabled); scheduleEvaluation() } }
    @Published var highFanThreshold: Int {
        didSet {
            let clamped = max(1500, min(7000, highFanThreshold))
            if clamped != highFanThreshold { highFanThreshold = clamped; return }
            saveSetting(Keys.highFanThreshold, clamped)
            scheduleEvaluation()
        }
    }
    @Published private(set) var appRules: [TurboAppRule]

    private weak var fanModel: FanModel?
    private var started = false
    private var timer: Timer?
    private let refreshQueue = DispatchQueue(label: "local.yadra.turbo.refresh", qos: .utility)
    private var refreshInFlight = false
    private var wakeObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private var powerSource: CFRunLoopSource?
    private var tempLatch = false
    private var fanLatch = false
    private var lastRequestedTarget: Bool?
    private var lastRequestTime = Date.distantPast
    private var didInitialEnforce = false
    private var suppressEvaluation = false
    private var pendingBudgetWrites = 0

    private override init() {
        let d = UserDefaults.standard
        desiredEnabled = d.object(forKey: Keys.desired) == nil ? true : d.bool(forKey: Keys.desired)
        applyOnLaunch = d.object(forKey: Keys.applyOnLaunch) == nil ? true : d.bool(forKey: Keys.applyOnLaunch)
        disableOnBattery = d.bool(forKey: Keys.disableOnBattery)
        lowBatteryEnabled = d.bool(forKey: Keys.lowBatteryEnabled)
        let low = d.object(forKey: Keys.lowBatteryThreshold) == nil ? 20 : d.integer(forKey: Keys.lowBatteryThreshold)
        lowBatteryThreshold = max(5, min(95, low))
        highTempEnabled = d.bool(forKey: Keys.highTempEnabled)
        let temp = d.object(forKey: Keys.highTempThreshold) == nil ? 90 : d.integer(forKey: Keys.highTempThreshold)
        highTempThreshold = max(45, min(105, temp))
        highFanEnabled = d.bool(forKey: Keys.highFanEnabled)
        let fan = d.object(forKey: Keys.highFanThreshold) == nil ? 4500 : d.integer(forKey: Keys.highFanThreshold)
        highFanThreshold = max(1500, min(7000, fan))
        if let data = d.data(forKey: Keys.appRules),
           let rules = try? JSONDecoder().decode([TurboAppRule].self, from: data) {
            appRules = rules
        } else {
            appRules = []
        }
        super.init()
    }

    // MARK: - Жизненный цикл

    func start(fanModel: FanModel) {
        self.fanModel = fanModel
        guard !started else {
            updateLiveMetrics()
            return
        }
        started = true
        updateLiveMetrics()
        refreshStatus(initial: true)

        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateLiveMetrics()
                self?.refreshStatus(initial: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    Task { @MainActor in
                        self?.updateLiveMetrics()
                        self?.enforceNow(force: true)
                    }
                }
            }
        }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in self?.handleAppLaunched(app) }
        }

        let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let model = Unmanaged<TurboModel>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                model.updateLiveMetrics()
                model.evaluateAndEnforce(force: false)
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        if let source {
            let ref = source.takeRetainedValue()
            powerSource = ref
            CFRunLoopAddSource(CFRunLoopGetMain(), ref, .commonModes)
        }
    }

    // MARK: - Вычисляемые свойства

    var supported: Bool { status?.supported ?? false }
    var actualEnabled: Bool? { status?.turbo_enabled }
    var isForcedOff: Bool { !forcedOffReasons.isEmpty }

    var isEnabledForUI: Bool {
        actualEnabled ?? desiredEnabled
    }

    var isToggleEnabled: Bool {
        guard supported, !isBusy, actualEnabled != nil else { return false }
        return !isForcedOff
    }

    var baseFrequencyText: String { Self.ghz(status?.base_mhz) }
    var maxFrequencyText: String { Self.ghz(status?.max_mhz) }

    var statusTitle: String {
        guard let st = status else { return L("Проверяем…", "Checking…") }
        if !st.supported { return L("Недоступно", "Unavailable") }
        guard st.known, let enabled = st.turbo_enabled else { return L("Состояние неизвестно", "State unknown") }
        if isForcedOff { return L("Отключён автоматически", "Disabled automatically") }
        return enabled ? L("Включён", "On") : L("Отключён", "Off")
    }

    var summaryStateText: String {
        guard let st = status else { return "…" }
        if !st.supported { return L("Недоступно", "Unavailable") }
        guard st.known, let enabled = st.turbo_enabled else { return "—" }
        if isForcedOff { return L("Выкл (авто)", "Off (auto)") }
        return enabled ? L("Включён", "On") : L("Отключён", "Off")
    }

    var menuBarText: String? {
        guard let st = status else { return nil }
        if !st.supported { return L("Turbo —", "Turbo —") }
        guard st.known, let enabled = st.turbo_enabled else { return L("Turbo ?", "Turbo ?") }
        if isForcedOff { return L("Turbo авто", "Turbo auto") }
        return enabled ? L("Turbo вкл", "Turbo on") : L("Turbo выкл", "Turbo off")
    }

    var speedAndTempText: String {
        guard let st = status, st.supported else {
            return L("Управление Turbo Boost доступно на Intel Mac с поддержкой Turbo Boost.",
                     "Turbo Boost control is available on Intel Macs with Turbo Boost support.")
        }
        var parts: [String] = [L("База \(baseFrequencyText)", "Base \(baseFrequencyText)"),
                               L("Turbo до \(maxFrequencyText)", "Turbo up to \(maxFrequencyText)")]
        if let rpm = maxFanRPM {
            parts.append("\(rpm) \(L("об/мин", "rpm"))")
        }
        return parts.joined(separator: " · ")
    }

    var forcedOffText: String? {
        guard isForcedOff else { return nil }
        return L("Отключён автоматически: ", "Disabled automatically: ") + forcedOffReasons.joined(separator: ", ")
    }

    var automationSummary: String {
        var parts: [String] = []
        if applyOnLaunch { parts.append(L("при запуске", "on launch")) }
        if disableOnBattery { parts.append(L("от батареи", "on battery")) }
        if lowBatteryEnabled { parts.append(L("заряд < \(lowBatteryThreshold) %", "battery < \(lowBatteryThreshold)%")) }
        if highTempEnabled { parts.append(L("CPU > \(highTempThreshold) °C", "CPU > \(highTempThreshold) °C")) }
        if highFanEnabled { parts.append(L("вентиляторы > \(highFanThreshold)", "fans > \(highFanThreshold)")) }
        if !appRules.isEmpty { parts.append(L("приложения: \(appRules.count)", "apps: \(appRules.count)")) }
        if parts.isEmpty { return L("Автоматизация выключена", "Automation is off") }
        return L("Автоматизация: ", "Automation: ") + parts.joined(separator: ", ")
    }

    private static func ghz(_ mhz: Int?) -> String {
        guard let mhz, mhz > 0 else { return "—" }
        return String(format: "%.2f %@", Double(mhz) / 1000.0, L("ГГц", "GHz"))
    }

    // MARK: - Опрос состояния

    private func tick() {
        updateLiveMetrics()
        refreshStatus(initial: false)
        evaluateAndEnforce(force: false)
    }

    func refreshStatus(initial: Bool = false) {
        guard !refreshInFlight, let url = Bundle.main.url(forResource: "turboctl", withExtension: nil) else { return }
        refreshInFlight = true
        let path = url.path
        refreshQueue.async { [weak self] in
            let (_, output) = ToolRunner.run(path: path, args: ["status", "--json"], timeout: 5)
            let decoded = try? JSONDecoder().decode(TurboStatus.self, from: Data(output.utf8))
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                if let decoded {
                    if self.status != decoded {
                        self.status = decoded
                    }
                    if self.lastRequestedTarget != nil, decoded.turbo_enabled == self.lastRequestedTarget {
                        self.lastRequestedTarget = nil
                    }
                    // В режиме запроса пароля внешнее состояние (например, после
                    // удаления помощника) считаем актуальным выбором пользователя.
                    if LaunchManager.shared.accessMode == .askPassword, !self.isBusy,
                       let actual = decoded.turbo_enabled, actual != self.desiredEnabled {
                        self.desiredEnabled = actual
                        self.saveSetting(Keys.desired, actual)
                    }
                }
                if initial {
                    self.evaluateAndEnforce(force: true)
                }
            }
        }
    }

    private func updateLiveMetrics() {
        if let f = fanModel {
            if let st = f.status {
                let temp = st.temps.cpu_c ?? st.temps.control_c
                if cpuTempC != temp { cpuTempC = temp }
            }
            let rpm = f.maxFanRPM
            if maxFanRPM != rpm { maxFanRPM = rpm }
        }
        readPowerSource()
        recomputeForcedReasons()
    }

    private func readPowerSource() {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
            if onBattery { onBattery = false }
            if batteryPercent != nil { batteryPercent = nil }
            return
        }
        let battery: Bool
        switch type as String {
        case kIOPSBatteryPowerValue:
            battery = true
        case kIOPSACPowerValue:
            battery = false
        default:
            battery = false
        }
        if onBattery != battery { onBattery = battery }
        var percent: Int?
        if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
                guard let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                      let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0 else { continue }
                let p = Int((Double(cur) / Double(maxCap) * 100.0).rounded())
                percent = max(0, min(100, p))
                break
            }
        }
        if batteryPercent != percent { batteryPercent = percent }
    }

    // MARK: - Автоматические правила

    private func recomputeForcedReasons() {
        let lm = LaunchManager.shared
        let autoActive = lm.accessMode == .helper && lm.helperUsable
        if !autoActive {
            if !forcedOffReasons.isEmpty { forcedOffReasons = [] }
            tempLatch = false
            fanLatch = false
            return
        }
        if highTempEnabled, let t = cpuTempC {
            if t >= Double(highTempThreshold) {
                tempLatch = true
            } else if tempLatch && t <= Double(highTempThreshold - 4) {
                tempLatch = false
            }
        } else {
            tempLatch = false
        }
        if highFanEnabled, let rpm = maxFanRPM {
            if rpm >= highFanThreshold {
                fanLatch = true
            } else if fanLatch && rpm <= highFanThreshold - 200 {
                fanLatch = false
            }
        } else {
            fanLatch = false
        }

        var reasons: [String] = []
        if disableOnBattery && onBattery {
            reasons.append(L("питание от батареи", "running on battery"))
        }
        if lowBatteryEnabled, let p = batteryPercent, p < lowBatteryThreshold {
            reasons.append(L("заряд батареи \(p) % ниже \(lowBatteryThreshold) %",
                             "battery \(p)% is below \(lowBatteryThreshold)%"))
        }
        if highTempEnabled && tempLatch, let t = cpuTempC {
            reasons.append(L("температура CPU \(Int(t.rounded())) °C (порог \(highTempThreshold) °C)",
                             "CPU temperature \(Int(t.rounded())) °C (limit \(highTempThreshold) °C)"))
        }
        if highFanEnabled && fanLatch, let rpm = maxFanRPM {
            reasons.append(L("обороты вентиляторов \(rpm) об/мин (порог \(highFanThreshold))",
                             "fan speed \(rpm) rpm (limit \(highFanThreshold))"))
        }
        if reasons != forcedOffReasons {
            forcedOffReasons = reasons
        }
    }

    private func scheduleEvaluation() {
        guard !suppressEvaluation, started else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            Task { @MainActor in
                self?.updateLiveMetrics()
                self?.evaluateAndEnforce(force: false)
            }
        }
    }

    private func evaluateAndEnforce(force: Bool) {
        guard let st = status, st.supported else { return }
        // Во время ручного переключения или установки помощника не вмешиваемся:
        // иначе периодическая проверка может перезаписать state.conf до того,
        // как демон успеет применить новое состояние.
        guard !isBusy else { return }
        recomputeForcedReasons()
        let lm = LaunchManager.shared
        let newAutoActive = lm.accessMode == .helper && lm.helperUsable
        if autoRulesActive != newAutoActive { autoRulesActive = newAutoActive }

        if !didInitialEnforce {
            didInitialEnforce = true
            if lm.accessMode == .helper, lm.helperUsable, applyOnLaunch {
                if let actual = st.turbo_enabled {
                    let target = forcedOffReasons.isEmpty ? desiredEnabled : false
                    if actual != target {
                        requestViaDaemon(target)
                    }
                }
                return
            }
        }
        guard autoRulesActive, let actual = st.turbo_enabled else { return }
        let target = forcedOffReasons.isEmpty ? desiredEnabled : false
        // Фиксируем целевое состояние в state.conf, чтобы при включённом
        // автозапуске yadrad восстановил Turbo Boost при входе в систему.
        if actual == target, YadraStateStore.shared.read().turboEnabled != target {
            YadraStateStore.shared.updateTurbo(target)
        }
        let needsEnforce = !forcedOffReasons.isEmpty || applyOnLaunch || force
        guard needsEnforce else { return }
        if actual != target {
            if !force, lastRequestedTarget == target,
               Date().timeIntervalSince(lastRequestTime) < 4.0 {
                return
            }
            requestViaDaemon(target)
        } else if lastRequestedTarget == target {
            lastRequestedTarget = nil
        }
    }

    private func enforceNow(force: Bool) {
        updateLiveMetrics()
        evaluateAndEnforce(force: force)
    }

    private func requestViaDaemon(_ enabled: Bool) {
        lastRequestedTarget = enabled
        lastRequestTime = Date()
        YadraStateStore.shared.updateTurbo(enabled)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            Task { @MainActor in
                self?.refreshStatus(initial: false)
            }
        }
    }

    // MARK: - Ручное управление

    func userSetEnabled(_ enabled: Bool) {
        guard !isBusy, let st = status, st.supported, let actual = st.turbo_enabled else { return }
        if enabled && isForcedOff {
            alertInfo = AlertInfo(
                title: L("Turbo Boost отключён автоматически", "Turbo Boost is disabled automatically"),
                message: (forcedOffText ?? "") + "\n\n" + L("Отключите соответствующее правило в разделе «Автоматизация», чтобы включить Turbo Boost.",
                                                           "Turn off the corresponding rule in Automation to enable Turbo Boost.")
            )
            return
        }
        if actual == enabled {
            desiredEnabled = enabled
            saveSetting(Keys.desired, enabled)
            return
        }
        let previousDesired = desiredEnabled
        desiredEnabled = enabled
        saveSetting(Keys.desired, enabled)
        lastError = nil
        alertInfo = nil

        let lm = LaunchManager.shared
        if lm.accessMode == .helper {
            if lm.helperUsable {
                isBusy = true
                requestViaDaemon(enabled)
                verifyToggleApplied(expected: enabled,
                                    previousDesired: previousDesired,
                                    deadline: Date().addingTimeInterval(12.0))
                return
            }
            isBusy = true
            lm.installHelperIfNeeded { [weak self] success, canceled, message in
                guard let self else { return }
                self.isBusy = false
                if success {
                    self.userSetEnabled(enabled)
                } else {
                    self.desiredEnabled = previousDesired
                    self.saveSetting(Keys.desired, previousDesired)
                    self.alertInfo = AlertInfo(
                        title: canceled ? L("Авторизация отменена", "Authorization canceled")
                                        : L("Не удалось установить фоновый помощник", "Couldn’t install the background helper"),
                        message: message ?? L("Неизвестная ошибка.", "Unknown error.")
                    )
                }
            }
            return
        }

        // Режим «Спрашивать пароль при каждом изменении».
        applyWithPassword(enabled, previousDesired: previousDesired)
    }

    /// Ждёт, пока фоновый помощник применит переключение (загрузка/выгрузка
    /// kext может занимать несколько секунд). Не откатывает выбор по первому
    /// устаревшему опросу статуса.
    private func verifyToggleApplied(expected: Bool, previousDesired: Bool, deadline: Date) {
        refreshStatus(initial: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if let now = self.status?.turbo_enabled, now == expected {
                    self.isBusy = false
                    self.lastRequestedTarget = nil
                    self.lastError = nil
                    self.evaluateAndEnforce(force: true)
                    return
                }
                if Date() >= deadline {
                    self.isBusy = false
                    self.lastRequestedTarget = nil
                    self.desiredEnabled = previousDesired
                    self.saveSetting(Keys.desired, previousDesired)
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось изменить Turbo Boost", "Couldn’t change Turbo Boost"),
                        message: L("Фоновый помощник не применил настройку. Проверьте раздел «Обновления» или перезапустите приложение.",
                                   "The background helper didn’t apply the setting. Check the Updates section or relaunch the app.")
                    )
                    self.refreshStatus(initial: false)
                    self.evaluateAndEnforce(force: true)
                    return
                }
                self.verifyToggleApplied(expected: expected,
                                         previousDesired: previousDesired,
                                         deadline: deadline)
            }
        }
    }

    private func applyWithPassword(_ enabled: Bool, previousDesired: Bool) {
        guard let turboURL = Bundle.main.url(forResource: "turboctl", withExtension: nil),
              let resources = Bundle.main.resourceURL else {
            desiredEnabled = previousDesired
            saveSetting(Keys.desired, previousDesired)
            alertInfo = AlertInfo(
                title: L("Не удалось изменить Turbo Boost", "Couldn’t change Turbo Boost"),
                message: L("В приложении не найден компонент turboctl.", "The bundled turboctl component is missing.")
            )
            return
        }
        isBusy = true
        let prompt = enabled
            ? L("«Hardware Control» хочет включить Turbo Boost. Введите пароль администратора, чтобы продолжить.",
                "Hardware Control wants to enable Turbo Boost. Enter your administrator password to continue.")
            : L("«Hardware Control» хочет отключить Turbo Boost. Введите пароль администратора, чтобы продолжить.",
                "Hardware Control wants to disable Turbo Boost. Enter your administrator password to continue.")
        let sourcePath = turboURL.path
        let kextURL = resources.appendingPathComponent("DisableTurboBoost.64bits.kext")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var stagedTurbo = ""
            var stagedKext = ""
            var stageError: String?
            do {
                stagedTurbo = try PrivilegedRunner.stageHelper(named: "turboctl", from: sourcePath)
                if !enabled {
                    stagedKext = try PrivilegedRunner.stageDirectory(named: "DisableTurboBoost.64bits.kext",
                                                                     from: kextURL.path)
                }
            } catch {
                stageError = L("Не удалось подготовить помощник: ", "Couldn’t prepare the helper: ") + error.localizedDescription
            }

            var result: PrivilegedRunner.Result?
            if stageError == nil {
                var args = [enabled ? "on" : "off", "--json"]
                if !enabled {
                    args += ["--source", stagedKext]
                }
                result = PrivilegedRunner.run(toolPath: stagedTurbo, args: args, prompt: prompt)
            }
            let output = result?.output
            let decoded: TurboApplyResponse? = output.flatMap {
                try? JSONDecoder().decode(TurboApplyResponse.self, from: Data($0.utf8))
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if let stageError {
                    self.desiredEnabled = previousDesired
                    self.saveSetting(Keys.desired, previousDesired)
                    self.alertInfo = AlertInfo(title: L("Ошибка подготовки", "Preparation error"), message: stageError)
                    return
                }
                guard let result else {
                    self.desiredEnabled = previousDesired
                    self.saveSetting(Keys.desired, previousDesired)
                    return
                }
                if result.rc != 0 {
                    let isCanceled = PrivilegedRunner.isCanceled(result.error)
                    self.desiredEnabled = previousDesired
                    self.saveSetting(Keys.desired, previousDesired)
                    if !isCanceled {
                        var message = decoded?.error ?? result.error ?? L("Неизвестная ошибка.", "Unknown error.")
                        if let detail = decoded?.detail, !detail.isEmpty {
                            message += "\n\n" + detail.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        self.lastError = message
                        self.alertInfo = AlertInfo(
                            title: enabled ? L("Не удалось включить Turbo Boost", "Couldn’t enable Turbo Boost")
                                           : L("Не удалось отключить Turbo Boost", "Couldn’t disable Turbo Boost"),
                            message: message
                        )
                    } else {
                        self.alertInfo = AlertInfo(title: L("Авторизация отменена", "Authorization canceled"),
                                                   message: result.error ?? L("Изменения не применены.", "No changes were made."))
                    }
                    if let st = decoded?.status { self.status = st }
                    self.refreshStatus(initial: false)
                    return
                }
                if let resp = decoded, resp.ok {
                    if let st = resp.status, self.status != st { self.status = st }
                    self.desiredEnabled = enabled
                    self.saveSetting(Keys.desired, enabled)
                    self.lastError = nil
                    self.lastRequestedTarget = nil
                } else {
                    let message = decoded?.error ?? L("Помощник вернул неожиданный ответ.", "The helper returned an unexpected response.")
                    self.desiredEnabled = previousDesired
                    self.saveSetting(Keys.desired, previousDesired)
                    self.lastError = message
                    self.alertInfo = AlertInfo(
                        title: enabled ? L("Не удалось включить Turbo Boost", "Couldn’t enable Turbo Boost")
                                       : L("Не удалось отключить Turbo Boost", "Couldn’t disable Turbo Boost"),
                        message: message
                    )
                }
                self.refreshStatus(initial: false)
                self.evaluateAndEnforce(force: true)
            }
        }
    }

    // MARK: - Правила для приложений

    func addAppRule(url: URL) {
        guard let bundle = Bundle(url: url) else { return }
        let bid = bundle.bundleIdentifier ?? url.path
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        if let idx = appRules.firstIndex(where: { $0.bundleID == bid }) {
            appRules[idx].name = name
        } else {
            appRules.append(TurboAppRule(bundleID: bid, name: name, action: "disable"))
        }
        persistAppRules()
    }

    func removeAppRule(_ rule: TurboAppRule) {
        appRules.removeAll { $0.bundleID == rule.bundleID }
        persistAppRules()
    }

    func setAppRuleAction(_ rule: TurboAppRule, action: String) {
        guard let idx = appRules.firstIndex(where: { $0.bundleID == rule.bundleID }) else { return }
        appRules[idx].action = (action == "enable") ? "enable" : "disable"
        persistAppRules()
    }

    private func persistAppRules() {
        if let data = try? JSONEncoder().encode(appRules) {
            UserDefaults.standard.set(data, forKey: Keys.appRules)
        }
    }

    private func handleAppLaunched(_ app: NSRunningApplication) {
        let bid = app.bundleIdentifier ?? ""
        let path = app.bundleURL?.path ?? ""
        guard let rule = appRules.first(where: { $0.bundleID == bid || (!path.isEmpty && $0.bundleID == path) }) else { return }
        let lm = LaunchManager.shared
        // Автоматические действия без пароля возможны только с фоновым помощником.
        guard lm.accessMode == .helper, lm.helperUsable else { return }
        let want = rule.action != "disable"
        desiredEnabled = want
        saveSetting(Keys.desired, want)
        let target = forcedOffReasons.isEmpty ? want : false
        if status?.turbo_enabled != target {
            requestViaDaemon(target)
        }
    }

    // MARK: - Сохранение настроек

    private func saveSetting(_ key: String, _ value: Any) {
        UserDefaults.standard.set(value, forKey: key)
    }
}
