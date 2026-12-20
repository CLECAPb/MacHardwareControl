import Foundation
import AppKit
import Combine
import Metal

// MARK: - Модели данных gpuctl

struct GpuAccelStats: Decodable, Equatable, Sendable {
    let vendor: String
    let powered_off: Bool
    let utilization_pct: Int?
    let core_clock_mhz: Int?
    let memory_clock_mhz: Int?
    let temperature_c: Int?
    let power_w: Int?
    let vram_used_bytes: UInt64?
    let vram_total_bytes: UInt64?
}

struct GpuFanInfo: Decodable, Equatable, Sendable, Identifiable {
    let index: Int
    let rpm: Double
    let min_rpm: Double?
    let max_rpm: Double?
    let target_rpm: Double?
    let mode: String?

    var id: Int { index }
    var isForced: Bool { mode == "forced" }
}

struct GpuTempsInfo: Decodable, Equatable, Sendable {
    let gpu_c: Double?
    let cpu_c: Double?
    let control_c: Double?
}

struct GpuModeInfo: Decodable, Equatable, Sendable {
    let battery: Int?
    let ac: Int?
}

struct GpuStatus: Decodable, Equatable, Sendable {
    let gpus: [GpuAccelStats]
    let fans: [GpuFanInfo]
    let fans_controllable: Bool?
    let temps: GpuTempsInfo
    let gpu_mode: GpuModeInfo

    func stat(for vendor: String) -> GpuAccelStats? {
        gpus.first { $0.vendor == vendor }
    }
}

private struct GpuSetModeResponse: Decodable, Sendable {
    let ok: Bool
    let requested_mode: Int?
    let error: String?
    let gpu_mode: GpuModeInfo?
    let status: GpuStatus?
}

// MARK: - Статическая информация о GPU (Metal)

struct GpuDeviceInfo: Identifiable, Equatable {
    let id: String          // "amd", "intel" или "other-N"
    let name: String
    let isDiscrete: Bool
    let isUnifiedMemory: Bool
    let vramBytes: UInt64
    let vramLabel: String
    let metalLabel: String

    var subtitle: String {
        if isDiscrete {
            return L("Дискретная · \(vramLabel) · \(metalLabel)", "Discrete · \(vramLabel) · \(metalLabel)")
        }
        if isUnifiedMemory {
            return L("Встроенная · \(vramLabel) общей памяти · \(metalLabel)",
                     "Integrated · \(vramLabel) shared memory · \(metalLabel)")
        }
        return L("Встроенная · \(vramLabel) · \(metalLabel)", "Integrated · \(vramLabel) · \(metalLabel)")
    }
}

func formatVramTotal(_ bytes: UInt64) -> String {
    let gib = Double(bytes) / 1_073_741_824.0
    if gib >= 1.0 {
        let s = String(format: "%.1f", gib).replacingOccurrences(of: ".", with: ",")
        let trimmed = s.hasSuffix(",0") ? String(s.dropLast(2)) : s
        return L("\(trimmed) ГБ", "\(trimmed) GB")
    }
    let mb = Int((Double(bytes) / 1_048_576.0).rounded())
    return L("\(mb) МБ", "\(mb) MB")
}

func formatVramUsed(_ bytes: UInt64) -> String {
    if bytes >= 1_073_741_824 {
        let s = String(format: "%.1f", Double(bytes) / 1_073_741_824.0).replacingOccurrences(of: ".", with: ",")
        return L("\(s) ГБ", "\(s) GB")
    }
    let mb = Int((Double(bytes) / 1_048_576.0).rounded())
    return L("\(mb) МБ", "\(mb) MB")
}

// MARK: - Режимы графики

/// Порядок сегментов в интерфейсе: Авто (2) · Дискретная (1) · Встроенная (0).
let gpuModesInOrder = [2, 1, 0]

func gpuModeShortLabel(_ mode: Int) -> String {
    switch mode {
    case 2: return L("Авто", "Auto")
    case 1: return L("Дискретная", "Discrete")
    case 0: return L("Встроенная", "Integrated")
    default: return "—"
    }
}

func gpuModeFullLabel(_ mode: Int) -> String {
    switch mode {
    case 2: return L("Автоматически", "Automatic")
    case 1: return L("Только дискретная", "Discrete only")
    case 0: return L("Только встроенная", "Integrated only")
    default: return L("Неизвестно", "Unknown")
    }
}

func gpuModeDescription(_ mode: Int?) -> String {
    switch mode {
    case 2:
        return L("Авто: macOS сама выбирает графику и включает дискретную видеокарту при нагрузке. "
                 + "Настройка сохраняется после перезагрузки.",
                 "Auto: macOS chooses the GPU automatically and enables the discrete GPU under load. "
                 + "The setting persists across restarts.")
    case 1:
        return L("Дискретная: дисплей и приложения работают на дискретной видеокарте — максимальная "
                 + "производительность и повышенный расход батареи. Настройка сохраняется после перезагрузки.",
                 "Discrete: the display and apps run on the discrete GPU — maximum performance "
                 + "and higher battery drain. The setting persists across restarts.")
    case 0:
        return L("Встроенная: дискретная видеокарта отключена — экономия батареи; внешние дисплеи могут "
                 + "быть недоступны. Настройка сохраняется после перезагрузки.",
                 "Integrated: the discrete GPU is turned off to save battery; external displays may be "
                 + "unavailable. The setting persists across restarts.")
    default:
        return L("Выберите режим графики. Настройка сохраняется после перезагрузки.",
                 "Choose a graphics mode. The setting persists across restarts.")
    }
}

// MARK: - Модель вкладки «Графика»

@MainActor
final class GpuModel: ObservableObject {
    @Published private(set) var status: GpuStatus?
    @Published private(set) var devices: [GpuDeviceInfo] = []
    @Published private(set) var selectedMode: Int?
    @Published private(set) var isBusy = false
    @Published var alertInfo: AlertInfo?

    private let helperURL: URL?
    private let refreshQueue = DispatchQueue(label: "local.yadra.gpu.refresh", qos: .utility)
    private var refreshTimer: Timer?
    private var refreshInFlight = false
    private var wakeObserver: NSObjectProtocol?
    private var userSelectedMode = false

    init() {
        helperURL = Bundle.main.url(forResource: "gpuctl", withExtension: nil)
        devices = loadGpuDevices()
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
        refresh(initial: true)

        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh(initial: false)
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
                self?.refresh(initial: false)
            }
        }
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    // MARK: Derived state

    var modeSupported: Bool {
        guard let gm = status?.gpu_mode else { return false }
        return gm.battery != nil || gm.ac != nil
    }

    var isModeApplied: Bool {
        guard let st = status, let selected = selectedMode else { return false }
        return st.gpu_mode.battery == selected && st.gpu_mode.ac == selected
    }

    var isAutoActive: Bool {
        guard let gm = status?.gpu_mode else { return false }
        return gm.battery == 2 && gm.ac == 2
    }

    var canApplyMode: Bool {
        status != nil && modeSupported && selectedMode != nil && !isModeApplied && !isBusy
    }

    var canResetToAuto: Bool {
        status != nil && modeSupported && !isAutoActive && !isBusy
    }

    var currentModeText: String {
        guard let gm = status?.gpu_mode else { return "—" }
        if let b = gm.battery, let a = gm.ac {
            if b == a {
                return gpuModeFullLabel(b)
            }
            return L("Батарея: \(gpuModeShortLabel(b)) · Сеть: \(gpuModeShortLabel(a))",
                     "Battery: \(gpuModeShortLabel(b)) · Power: \(gpuModeShortLabel(a))")
        }
        if let b = gm.battery {
            return L("Батарея: \(gpuModeShortLabel(b))", "Battery: \(gpuModeShortLabel(b))")
        }
        if let a = gm.ac {
            return L("Сеть: \(gpuModeShortLabel(a))", "Power: \(gpuModeShortLabel(a))")
        }
        return L("Недоступно", "Unavailable")
    }

    var amdStats: GpuAccelStats? {
        status?.stat(for: "amd")
    }

    var intelStats: GpuAccelStats? {
        status?.stat(for: "intel")
    }

    /// Текущий действующий режим графики (для сохранения в state.conf).
    var currentModeForState: Int? {
        guard let gm = status?.gpu_mode else { return nil }
        if let b = gm.battery, let a = gm.ac, b == a {
            return b
        }
        return gm.ac ?? gm.battery
    }

    // MARK: Actions

    func selectMode(_ mode: Int) {
        guard !isBusy, modeSupported, gpuModesInOrder.contains(mode) else { return }
        selectedMode = mode
        userSelectedMode = true
    }

    func applySelectedMode() {
        guard canApplyMode, let mode = selectedMode else { return }
        applyMode(mode)
    }

    func resetToAuto() {
        guard canResetToAuto else { return }
        selectedMode = 2
        userSelectedMode = true
        applyMode(2)
    }

    /// Выбор режима графики из верхней панели: применяет сразу (или синхронизирует
    /// выбор, если этот режим уже действует).
    func chooseMode(_ mode: Int) {
        guard !isBusy, modeSupported, gpuModesInOrder.contains(mode) else { return }
        if let gm = status?.gpu_mode, gm.battery == mode && gm.ac == mode {
            selectedMode = mode
            userSelectedMode = false
            return
        }
        selectedMode = mode
        userSelectedMode = true
        applyMode(mode)
    }

    private func applyMode(_ mode: Int) {
        guard !isBusy else { return }

        // Режим «Дать доступ программе»: режим применяется через помощника без пароля.
        if LaunchManager.shared.accessMode == .helper {
            if LaunchManager.shared.helperInstalled {
                applyViaDaemon(mode)
                return
            }
            isBusy = true
            alertInfo = nil
            LaunchManager.shared.installHelperIfNeeded { [weak self] success, canceled, message in
                guard let self else { return }
                self.isBusy = false
                if success {
                    self.applyViaDaemon(mode)
                } else {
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
        applyWithPassword(mode)
    }

    private func applyWithPassword(_ mode: Int) {
        guard let helperURL else {
            alertInfo = AlertInfo(
                title: L("Не удалось изменить режим графики", "Couldn’t change graphics mode"),
                message: L("В приложении не найден компонент gpuctl.", "The bundled gpuctl component is missing.")
            )
            return
        }
        isBusy = true
        alertInfo = nil
        let sourcePath = helperURL.path
        let prompt = L("«Hardware Control» хочет изменить режим графики. Введите пароль администратора, чтобы продолжить.",
                       "Hardware Control wants to change the graphics mode. Enter your administrator password to continue.")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var stagedPath = ""
            var stageError: String?
            do {
                stagedPath = try PrivilegedRunner.stageHelper(named: "gpuctl", from: sourcePath)
            } catch {
                stageError = L("Не удалось подготовить помощник: ", "Couldn’t prepare the helper: ") + error.localizedDescription
            }

            var result: PrivilegedRunner.Result?
            if stageError == nil {
                result = PrivilegedRunner.run(
                    toolPath: stagedPath,
                    args: ["set-mode", String(mode), "--json"],
                    prompt: prompt
                )
            }

            let output = result?.output
            let decoded: GpuSetModeResponse?
            if let output {
                decoded = try? JSONDecoder().decode(GpuSetModeResponse.self, from: Data(output.utf8))
            } else {
                decoded = nil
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
                guard let result else { return }
                if result.rc != 0 {
                    let isCanceled = PrivilegedRunner.isCanceled(result.error)
                    self.alertInfo = AlertInfo(
                        title: isCanceled ? L("Авторизация отменена", "Authorization canceled")
                                          : L("Не удалось изменить режим графики", "Couldn’t change graphics mode"),
                        message: result.error ?? L("Неизвестная ошибка.", "Unknown error.")
                    )
                    return
                }
                guard let resp = decoded else {
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось изменить режим графики", "Couldn’t change graphics mode"),
                        message: L("Помощник вернул неожиданный ответ.", "The helper returned an unexpected response.")
                            + " " + (output ?? "")
                    )
                    return
                }
                if resp.ok, let newStatus = resp.status {
                    self.userSelectedMode = false
                    self.applyStatus(newStatus, initial: false)
                } else {
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось изменить режим графики", "Couldn’t change graphics mode"),
                        message: resp.error ?? L("Неизвестная ошибка.", "Unknown error.")
                    )
                    self.refresh(initial: false)
                }
            }
        }
    }

    private func applyViaDaemon(_ mode: Int) {
        isBusy = true
        alertInfo = nil
        selectedMode = mode
        userSelectedMode = false
        YadraStateStore.shared.updateGpuMode(mode)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self else { return }
            self.isBusy = false
            self.refresh(initial: false)
        }
    }

    // MARK: Refresh

    func refresh(initial: Bool = false) {
        guard !isBusy, !refreshInFlight else { return }
        guard let helperURL else {
            if initial && alertInfo == nil {
                alertInfo = AlertInfo(
                    title: L("Не удалось прочитать состояние", "Couldn’t read state"),
                    message: L("Внутри приложения не найден помощник gpuctl.",
                               "The bundled gpuctl helper is missing.")
                )
            }
            return
        }
        refreshInFlight = true
        let path = helperURL.path

        refreshQueue.async { [weak self] in
            let (_, output) = GpuModel.runProcess(path: path, args: ["status", "--json"])
            let decoded = try? JSONDecoder().decode(GpuStatus.self, from: Data(output.utf8))

            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                guard let st = decoded else {
                    if initial && self.status == nil && self.alertInfo == nil {
                        self.alertInfo = AlertInfo(
                            title: L("Не удалось прочитать состояние", "Couldn’t read state"),
                            message: L("Помощник gpuctl не вернул данные о видеокартах.",
                                       "The gpuctl helper returned no GPU data.")
                        )
                    }
                    return
                }
                self.applyStatus(st, initial: initial)
            }
        }
    }

    private func applyStatus(_ st: GpuStatus, initial: Bool) {
        status = st
        if !userSelectedMode {
            let b = st.gpu_mode.battery
            let a = st.gpu_mode.ac
            if let b, let a, b == a {
                selectedMode = b
            } else if b == nil && a == nil {
                selectedMode = nil
            } else if selectedMode == nil {
                // Режимы для батареи и сети различаются — не выбираем сегмент автоматически.
            }
        }
    }

    // MARK: Helpers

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

func cleanGpuName(_ raw: String) -> String {
    var s = raw
    s = s.replacingOccurrences(of: "(R) ", with: " ")
    s = s.replacingOccurrences(of: "(TM) ", with: " ")
    s = s.replacingOccurrences(of: "(R)", with: "")
    s = s.replacingOccurrences(of: "(TM)", with: "")
    return s
}

/// Список GPU из Metal: дискретная (не unified, не low power) — первой.
func loadGpuDevices() -> [GpuDeviceInfo] {
    let all = MTLCopyAllDevices()
    var result: [GpuDeviceInfo] = []
    for (index, device) in all.enumerated() {
        let rawName = device.name
        let lower = rawName.lowercased()
        let id: String
        if lower.contains("amd") || lower.contains("radeon") {
            id = "amd"
        } else if lower.contains("intel") {
            id = "intel"
        } else {
            id = "other-\(index)"
        }
        let metalLabel: String
        if #available(macOS 13.0, *) {
            metalLabel = device.supportsFamily(.metal3) ? "Metal 3" : "Metal"
        } else {
            metalLabel = "Metal"
        }
        let vram = device.recommendedMaxWorkingSetSize
        let discrete = !device.isLowPower && !device.hasUnifiedMemory
        result.append(
            GpuDeviceInfo(
                id: id,
                name: cleanGpuName(rawName),
                isDiscrete: discrete,
                isUnifiedMemory: device.hasUnifiedMemory,
                vramBytes: vram,
                vramLabel: formatVramTotal(vram),
                metalLabel: metalLabel
            )
        )
    }
    return result.sorted { lhs, rhs in
        if lhs.isDiscrete != rhs.isDiscrete {
            return lhs.isDiscrete && !rhs.isDiscrete
        }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
}
