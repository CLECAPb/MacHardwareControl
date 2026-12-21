import Foundation
import AppKit
import Combine

// MARK: - Файл состояния для фонового помощника

struct YadraDaemonState: Equatable {
    var cores: Int?
    var gpuMode: Int?
    var turboEnabled: Bool?
    var fanMode: String
    var fanCurves: [Int: [FanCurvePoint]]
    var restore: Bool
    var revision: Int

    init(cores: Int? = nil,
         gpuMode: Int? = nil,
         turboEnabled: Bool? = nil,
         fanMode: String = "auto",
         fanCurves: [Int: [FanCurvePoint]] = [:],
         restore: Bool = false,
         revision: Int = 0) {
        self.cores = cores
        self.gpuMode = gpuMode
        self.turboEnabled = turboEnabled
        self.fanMode = fanMode
        self.fanCurves = fanCurves
        self.restore = restore
        self.revision = revision
    }
}

/// Хранилище ~/Library/Application Support/Yadra/state.conf.
/// Его читает root-помощник yadrad и применяет настройки при старте системы
/// (если restore=1) и при каждом изменении.
final class YadraStateStore {
    static let shared = YadraStateStore()

    private let lock = NSLock()
    private let fm = FileManager.default
    let supportDir: URL

    var stateURL: URL { supportDir.appendingPathComponent("state.conf") }
    var supportDirPath: String { supportDir.path }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        supportDir = base.appendingPathComponent("Yadra", isDirectory: true)
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: supportDir.path)
    }

    func read() -> YadraDaemonState {
        lock.lock()
        defer { lock.unlock() }
        return readUnlocked()
    }

    func write(_ state: YadraDaemonState) {
        lock.lock()
        defer { lock.unlock() }
        writeUnlocked(state)
    }

    func updateCores(_ cores: Int) {
        lock.lock()
        defer { lock.unlock() }
        var state = readUnlocked()
        state.cores = cores
        writeUnlocked(state)
    }

    func updateTurbo(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        var state = readUnlocked()
        state.turboEnabled = enabled
        writeUnlocked(state)
    }

    func updateGpuMode(_ mode: Int) {
        lock.lock()
        defer { lock.unlock() }
        var state = readUnlocked()
        state.gpuMode = mode
        writeUnlocked(state)
    }

    func updateFan(mode: String, curves: [Int: [FanCurvePoint]]) {
        lock.lock()
        defer { lock.unlock() }
        var state = readUnlocked()
        state.fanMode = mode
        state.fanCurves = curves
        writeUnlocked(state)
    }

    private func readUnlocked() -> YadraDaemonState {
        var state = YadraDaemonState()
        guard let data = try? Data(contentsOf: stateURL),
              let text = String(data: data, encoding: .utf8) else {
            return state
        }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "cores":
                state.cores = Int(value)
            case "gpu_mode":
                state.gpuMode = Int(value)
            case "turbo":
                if value == "1" || value.lowercased() == "true" {
                    state.turboEnabled = true
                } else if value == "0" || value.lowercased() == "false" {
                    state.turboEnabled = false
                }
            case "fan_mode":
                state.fanMode = value
            case "restore":
                state.restore = (value == "1" || value.lowercased() == "true")
            case "revision":
                state.revision = Int(value) ?? 0
            default:
                if key.hasPrefix("fan"), let index = Int(key.dropFirst(3)) {
                    let points = parseCurve(value)
                    if points.count >= 2 {
                        state.fanCurves[index] = points
                    }
                }
            }
        }
        return state
    }

    private func writeUnlocked(_ state: YadraDaemonState) {
        // revision увеличивается при каждой записи, чтобы yadrad гарантированно
        // замечал изменения даже при совпадающих значениях параметров.
        let existing = readUnlocked()
        let revision = max(state.revision, existing.revision) + 1
        var lines: [String] = ["version=1", "revision=\(revision)"]
        lines.append("restore=\(state.restore ? 1 : 0)")
        if let cores = state.cores {
            lines.append("cores=\(cores)")
        }
        if let gpuMode = state.gpuMode {
            lines.append("gpu_mode=\(gpuMode)")
        }
        if let turbo = state.turboEnabled {
            lines.append("turbo=\(turbo ? 1 : 0)")
        }
        lines.append("fan_mode=\(state.fanMode)")
        for index in state.fanCurves.keys.sorted() {
            guard let points = state.fanCurves[index], points.count >= 2 else { continue }
            let token = points
                .map { "\(Int($0.temp.rounded())):\(Int($0.rpm.rounded()))" }
                .joined(separator: ",")
            lines.append("fan\(index)=\(token)")
        }
        let text = lines.joined(separator: "\n") + "\n"
        do {
            try fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try Data(text.utf8).write(to: stateURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateURL.path)
        } catch {
            // Файл состояния не критичен для работы приложения без помощника.
        }
    }

    private func parseCurve(_ value: String) -> [FanCurvePoint] {
        var points: [FanCurvePoint] = []
        for item in value.split(separator: ",") {
            let parts = item.split(separator: ":")
            guard parts.count == 2,
                  let temp = Double(parts[0]),
                  let rpm = Double(parts[1]) else {
                return []
            }
            points.append(FanCurvePoint(temp: temp, rpm: rpm))
        }
        return points.sorted { $0.temp < $1.temp }
    }
}

// MARK: - Доступ и фоновый помощник

/// Режим доступа к привилегированным настройкам:
/// - askPassword — пароль администратора запрашивается при каждом изменении;
/// - helper — один раз выданный доступ через фоновый помощник (без пароля).
enum AccessMode: String {
    case askPassword = "ask"
    case helper = "helper"
}

/// Один раз установленный root-помощник (LaunchDaemon local.yadra.helper)
/// выполняет все привилегированные действия без повторного ввода пароля.
/// Тумблер «Запускать вместе с macOS» управляет только агентом входа
/// (~/Library/LaunchAgents/local.yadra.app.plist) и флагом restore в state.conf.
@MainActor
final class LaunchManager: ObservableObject {
    static let shared = LaunchManager()
    /// Новый ключ по сравнению с 1.0.0: старые сохранённые значения больше не
    /// включают режим «без пароля» по умолчанию.
    static let accessModeDefaultsKey = "accessModeV2"
    static let previousAccessModeDefaultsKey = "accessModeV1"
    /// Версия установленного фонового помощника (файл /Library/PrivilegedHelperTools/yadra/version).
    static let bundledHelperVersion = "3"
    private static let helperVersionPath = "/Library/PrivilegedHelperTools/yadra/version"

    static var helperInstallPrompt: String {
        L("«Hardware Control» хочет установить фоновый помощник, чтобы управлять ядрами, "
          + "графикой и вентиляторами без повторного ввода пароля. "
          + "Введите пароль администратора, чтобы продолжить.",
          "Hardware Control wants to install a background helper to control cores, graphics, "
          + "and fans without asking for a password again. "
          + "Enter your administrator password to continue.")
    }

    static var helperUpdatePrompt: String {
        L("«Hardware Control» хочет обновить фоновый помощник для новой версии приложения. "
          + "Введите пароль администратора, чтобы продолжить.",
          "Hardware Control wants to update the background helper for the new version of the app. "
          + "Enter your administrator password to continue.")
    }

    @Published private(set) var helperInstalled: Bool
    @Published private(set) var loginAgentInstalled: Bool
    @Published private(set) var accessMode: AccessMode
    @Published private(set) var isBusy = false
    @Published var alertInfo: AlertInfo?

    private let fm = FileManager.default
    private let helperDir = "/Library/PrivilegedHelperTools/yadra"
    private let daemonPlist = "/Library/LaunchDaemons/local.yadra.helper.plist"

    private var isInstallingHelper = false
    private var didPromptHelperUpdate = false
    private var pendingHelperCompletions: [(Bool, Bool, String?) -> Void] = []
    private weak var coreModel: CoreModel?
    private weak var gpuModel: GpuModel?
    private weak var fanModel: FanModel?
    private var didReconcile = false

    private var agentPlistURL: URL {
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.yadra.app.plist")
    }

    private init() {
        let installed = LaunchManager.checkHelperInstalled()
        helperInstalled = installed
        let agentURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/local.yadra.app.plist")
        loginAgentInstalled = FileManager.default.fileExists(atPath: agentURL.path)
        if let raw = UserDefaults.standard.string(forKey: LaunchManager.accessModeDefaultsKey),
           let saved = AccessMode(rawValue: raw) {
            accessMode = saved
        } else {
            // По умолчанию всегда запрашиваем пароль при каждом изменении.
            // Постоянный доступ («без пароля») включается только вручную.
            accessMode = .askPassword
        }
        UserDefaults.standard.removeObject(forKey: LaunchManager.previousAccessModeDefaultsKey)
    }

    private func saveAccessMode(_ mode: AccessMode) {
        accessMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: LaunchManager.accessModeDefaultsKey)
    }

    private static func checkHelperInstalled() -> Bool {
        FileManager.default.isExecutableFile(atPath: "/Library/PrivilegedHelperTools/yadra/yadrad") &&
        FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/local.yadra.helper.plist")
    }

    private static func installedHelperVersion() -> String? {
        guard let raw = try? String(contentsOfFile: helperVersionPath, encoding: .utf8) else {
            return nil
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Установлен ли помощник актуальной версии (или его нужно переустановить
    /// после обновления приложения).
    var helperUpdateRequired: Bool {
        helperInstalled && LaunchManager.installedHelperVersion() != LaunchManager.bundledHelperVersion
    }

    /// Помощник установлен и готов к работе без обновления.
    var helperUsable: Bool {
        helperInstalled && !helperUpdateRequired
    }

    /// Тумблер «Запускать вместе с macOS»: помощник установлен и агент входа добавлен.
    var restoreEnabled: Bool {
        helperInstalled && loginAgentInstalled
    }

    func refreshStatus() {
        helperInstalled = LaunchManager.checkHelperInstalled()
        loginAgentInstalled = fm.fileExists(atPath: agentPlistURL.path)
    }

    // MARK: Привязка моделей

    /// Вызывается при появлении интерфейса: даёт помощнику доступ к актуальным
    /// моделям для сохранения состояния и синхронизации после перезагрузки.
    func attach(coreModel: CoreModel, gpuModel: GpuModel, fanModel: FanModel) {
        self.coreModel = coreModel
        self.gpuModel = gpuModel
        self.fanModel = fanModel
        updateHelperIfNeededInBackground()
        reconcileStateWithActualIfNeeded()
    }

    /// После обновления приложения установленный помощник может быть старой
    /// версии. В режиме постоянного доступа один раз предлагаем его обновить.
    private func updateHelperIfNeededInBackground() {
        guard !didPromptHelperUpdate else { return }
        guard accessMode == .helper, helperUpdateRequired, !isInstallingHelper else { return }
        didPromptHelperUpdate = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.accessMode == .helper, self.helperUpdateRequired else { return }
            self.installHelperIfNeeded { [weak self] success, canceled, message in
                guard let self else { return }
                if success {
                    self.coreModel?.refresh(initial: false)
                    self.gpuModel?.refresh(initial: false)
                    self.fanModel?.refresh()
                } else if !canceled {
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось обновить фоновый помощник",
                                 "Couldn’t update the background helper"),
                        message: message ?? L("Неизвестная ошибка.", "Unknown error.")
                    )
                }
            }
        }
    }

    // MARK: Тумблер автозапуска с восстановлением

    func setRestoreEnabled(_ enabled: Bool,
                           coreModel: CoreModel,
                           gpuModel: GpuModel,
                           fanModel: FanModel) {
        attach(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        guard !isBusy else { return }
        // Автозапуск с восстановлением настроек работает только в режиме
        // выданного доступа (фоновый помощник).
        if enabled && accessMode != .helper {
            return
        }
        if enabled == restoreEnabled {
            return
        }
        if enabled {
            enableRestore()
        } else {
            disableRestore()
        }
    }

    private func enableRestore() {
        isBusy = true
        alertInfo = nil

        installHelperIfNeeded { [weak self] success, canceled, message in
            guard let self else { return }
            guard success else {
                self.refreshStatus()
                self.isBusy = false
                self.alertInfo = AlertInfo(
                    title: canceled ? L("Авторизация отменена", "Authorization canceled")
                                    : L("Не удалось включить автозапуск", "Couldn’t enable launch at login"),
                    message: message ?? L("Не удалось установить фоновый помощник.",
                                          "Couldn’t install the background helper.")
                )
                return
            }

            // Помощник установлен — добавляем агент входа (без пароля).
            self.isBusy = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var agentError: String?
                do {
                    try LaunchManager.installLoginAgent()
                } catch {
                    agentError = error.localizedDescription
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.refreshStatus()
                    self.isBusy = false
                    if let agentError {
                        self.persistCurrentState(restore: false)
                        self.alertInfo = AlertInfo(
                            title: L("Не удалось настроить автозапуск приложения",
                                     "Couldn’t set up launch at login"),
                            message: agentError
                        )
                        return
                    }
                    self.persistCurrentState(restore: true)
                    self.coreModel?.refresh(initial: false)
                    self.gpuModel?.refresh(initial: false)
                    self.fanModel?.refresh()
                }
            }
        }
    }

    private func disableRestore() {
        isBusy = true
        alertInfo = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            LaunchManager.uninstallLoginAgent()
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshStatus()
                self.isBusy = false
                // Помощник остаётся установленным и продолжает управлять
                // без пароля; после перезагрузки настройки не восстанавливаются.
                self.persistCurrentState(restore: false)
                self.coreModel?.refresh(initial: false)
                self.gpuModel?.refresh(initial: false)
                self.fanModel?.refresh()
            }
        }
    }

    // MARK: Выбор режима доступа

    /// Переключает режим доступа: спрашивать пароль каждый раз или выдать
    /// программе постоянный доступ через фоновый помощник.
    func setAccessMode(_ mode: AccessMode,
                       coreModel: CoreModel,
                       gpuModel: GpuModel,
                       fanModel: FanModel) {
        attach(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        guard !isBusy else { return }
        alertInfo = nil
        if mode == .helper {
            if accessMode == .helper && helperUsable { return }
            enableHelperAccess()
        } else {
            if accessMode == .askPassword && !helperInstalled {
                fanModel.prepareForPasswordAccess()
                uninstallLoginAgentIfNeeded()
                refreshStatus()
                return
            }
            enablePasswordAccess()
        }
    }

    private func enableHelperAccess() {
        isBusy = true
        // Закрываем временную root-сессию вентиляторов, если она была в режиме пароля.
        fanModel?.prepareForHelperAccess()
        installHelperIfNeeded { [weak self] success, canceled, message in
            guard let self else { return }
            self.refreshStatus()
            self.isBusy = false
            guard success else {
                self.alertInfo = AlertInfo(
                    title: canceled ? L("Авторизация отменена", "Authorization canceled")
                                    : L("Не удалось включить доступ для программы",
                                        "Couldn’t grant access to the app"),
                    message: message ?? L("Не удалось установить фоновый помощник.",
                                          "Couldn’t install the background helper.")
                )
                return
            }
            self.saveAccessMode(.helper)
            self.persistCurrentState(restore: self.loginAgentInstalled)
            self.coreModel?.refresh(initial: false)
            self.gpuModel?.refresh(initial: false)
            self.fanModel?.refresh()
        }
    }

    private func enablePasswordAccess() {
        guard helperInstalled else {
            saveAccessMode(.askPassword)
            uninstallLoginAgentIfNeeded()
            refreshStatus()
            fanModel?.prepareForPasswordAccess()
            coreModel?.refresh(initial: false)
            gpuModel?.refresh(initial: false)
            fanModel?.refresh()
            return
        }
        isBusy = true
        let prompt = L("«Hardware Control» хочет удалить фоновый помощник, чтобы запрашивать пароль при каждом изменении настроек. "
                       + "Введите пароль администратора, чтобы продолжить.",
                       "Hardware Control wants to remove the background helper so that a password is requested for every settings change. "
                       + "Enter your administrator password to continue.")
        let fallbackError = L("Не удалось удалить фоновый помощник.",
                              "Couldn’t remove the background helper.")
        let canceledText = L("Авторизация отменена — изменения не применены.",
                             "Authorization was canceled — no changes were made.")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var errorMessage: String?
            var canceled = false
            do {
                guard let setupURL = Bundle.main.url(forResource: "yadrasetup", withExtension: nil) else {
                    throw PrivilegedSessionError(message: L("В приложении не найден компонент yadrasetup.",
                                                            "The bundled yadrasetup component is missing."))
                }
                let staged = try PrivilegedRunner.stageHelper(named: "yadrasetup", from: setupURL.path)
                let result = PrivilegedRunner.run(toolPath: staged, args: ["uninstall"], prompt: prompt)
                if result.rc != 0 {
                    if PrivilegedRunner.isCanceled(result.error) {
                        canceled = true
                        errorMessage = canceledText
                    } else {
                        errorMessage = result.error ?? fallbackError
                    }
                } else if !(result.output ?? "").contains("\"ok\":true") {
                    errorMessage = LaunchManager.extractError(from: result.output ?? "") ?? fallbackError
                }
            } catch {
                errorMessage = error.localizedDescription
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if let errorMessage {
                    self.refreshStatus()
                    self.alertInfo = AlertInfo(
                        title: canceled ? L("Авторизация отменена", "Authorization canceled")
                                        : L("Не удалось удалить фоновый помощник",
                                            "Couldn’t remove the background helper"),
                        message: errorMessage
                    )
                    return
                }
                LaunchManager.uninstallLoginAgent()
                self.refreshStatus()
                self.saveAccessMode(.askPassword)
                self.fanModel?.prepareForPasswordAccess()
                self.persistCurrentState(restore: false)
                self.coreModel?.refresh(initial: false)
                self.gpuModel?.refresh(initial: false)
                self.fanModel?.refresh()
            }
        }
    }

    private func uninstallLoginAgentIfNeeded() {
        guard loginAgentInstalled || fm.fileExists(atPath: agentPlistURL.path) else { return }
        LaunchManager.uninstallLoginAgent()
        refreshStatus()
    }

    // MARK: Одноразовая установка помощника

    /// Устанавливает фоновый помощник, если его ещё нет. Пароль администратора
    /// запрашивается один раз; параллельные вызовы ждут одну и ту же установку.
    /// completion(success, canceled, errorMessage) вызывается в главном потоке.
    func installHelperIfNeeded(completion: @escaping (_ success: Bool, _ canceled: Bool, _ message: String?) -> Void) {
        if helperUsable {
            completion(true, false, nil)
            return
        }
        let isUpdate = helperInstalled
        pendingHelperCompletions.append(completion)
        if isInstallingHelper {
            return
        }
        isInstallingHelper = true
        isBusy = true
        alertInfo = nil

        // Фиксируем актуальные настройки до старта демона, чтобы yadrad
        // стартовал с корректным baseline (restore=0 не применяет их повторно).
        persistCurrentState(restore: loginAgentInstalled)

        let supportDir = YadraStateStore.shared.supportDirPath
        let prompt = isUpdate ? LaunchManager.helperUpdatePrompt : LaunchManager.helperInstallPrompt

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var errorMessage: String?
            var canceled = false
            do {
                let setupPath = try LaunchManager.stageInstaller()
                let stagedDir = URL(fileURLWithPath: setupPath).deletingLastPathComponent().path
                let result = PrivilegedRunner.run(
                    toolPath: setupPath,
                    args: ["install", stagedDir, supportDir],
                    prompt: prompt
                )
                if result.rc != 0 {
                    if PrivilegedRunner.isCanceled(result.error) {
                        canceled = true
                        errorMessage = L("Авторизация отменена — изменения не применены.",
                                        "Authorization was canceled — no changes were made.")
                    } else {
                        errorMessage = result.error ?? L("Не удалось установить фоновый помощник.",
                                                         "Couldn’t install the background helper.")
                    }
                } else if !(result.output ?? "").contains("\"ok\":true") {
                    errorMessage = LaunchManager.extractError(from: result.output ?? "")
                        ?? L("Не удалось установить фоновый помощник.",
                             "Couldn’t install the background helper.")
                }
            } catch {
                errorMessage = error.localizedDescription
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshStatus()
                self.isInstallingHelper = false
                self.isBusy = false
                var success = self.helperUsable && errorMessage == nil
                if !success, errorMessage == nil {
                    errorMessage = L("Не удалось установить фоновый помощник.",
                                     "Couldn’t install the background helper.")
                }
                if !success {
                    success = false
                }
                let callbacks = self.pendingHelperCompletions
                self.pendingHelperCompletions.removeAll()
                for callback in callbacks {
                    callback(success, canceled, errorMessage)
                }
            }
        }
    }

    // MARK: Состояние

    /// Сохраняет текущие настройки в state.conf для фонового помощника.
    /// restore: nil — по состоянию тумблера (агент входа установлен).
    func persistCurrentState(restore: Bool? = nil) {
        let existing = YadraStateStore.shared.read()
        var cores = existing.cores
        var gpuMode = existing.gpuMode
        let turbo = existing.turboEnabled
        var fanMode = existing.fanMode
        var curves = existing.fanCurves

        if let coreModel, let st = coreModel.status, st.active_cores >= 1 {
            cores = st.active_cores
        }
        if let gpuModel, let mode = gpuModel.currentModeForState {
            gpuMode = mode
        }
        if let fanModel {
            let fanState = fanModel.currentStateForDaemon()
            if !fanState.curves.isEmpty {
                curves = fanState.curves
            }
            if fanModel.status != nil {
                fanMode = fanState.mode
            }
        }
        let flag = restore ?? loginAgentInstalled
        YadraStateStore.shared.write(
            YadraDaemonState(
                cores: cores,
                gpuMode: gpuMode,
                turboEnabled: turbo,
                fanMode: fanMode,
                fanCurves: curves,
                restore: flag
            )
        )
    }

    /// При запуске приложения с установленным помощником, но выключенным
    /// восстановлением (restore=0), синхронизирует state.conf с фактическим
    /// состоянием системы: после перезагрузки настройки не восстанавливались,
    /// поэтому в файле могли остаться значения прошлой сессии.
    func reconcileStateWithActualIfNeeded() {
        guard !didReconcile else { return }
        didReconcile = true
        guard helperInstalled, accessMode == .helper else { return }
        let initialState = YadraStateStore.shared.read()
        guard !initialState.restore else { return }
        let corePath = Bundle.main.url(forResource: "corectl", withExtension: nil)?.path
        let gpuPath = Bundle.main.url(forResource: "gpuctl", withExtension: nil)?.path

        let initialRevision = initialState.revision
        LaunchManager.performReconcile(corePath: corePath, gpuPath: gpuPath, initialRevision: initialRevision)
    }

    nonisolated private static func readActualCores(_ corePath: String?) -> Int? {
        guard let corePath else { return nil }
        let output = runProcess(path: corePath, args: ["status", "--json"])
        guard let st = try? JSONDecoder().decode(CoreStatus.self, from: Data(output.utf8)),
              st.active_cores >= 1 else { return nil }
        return st.active_cores
    }

    nonisolated private static func readActualGpu(_ gpuPath: String?) -> (mode: Int?, fanForced: Bool?) {
        guard let gpuPath else { return (nil, nil) }
        let output = runProcess(path: gpuPath, args: ["status", "--json"])
        guard let st = try? JSONDecoder().decode(GpuStatus.self, from: Data(output.utf8)) else {
            return (nil, nil)
        }
        let gm = st.gpu_mode
        var mode: Int?
        if let b = gm.battery, let a = gm.ac, b == a {
            mode = b
        } else if let a = gm.ac {
            mode = a
        } else if let b = gm.battery {
            mode = b
        }
        let forced = st.fans.contains { $0.mode == "forced" }
        return (mode, forced)
    }

    nonisolated private static func performReconcile(corePath: String?, gpuPath: String?, initialRevision: Int) {
        DispatchQueue.global(qos: .utility).async {
            let actualCores = readActualCores(corePath)
            let gpu = readActualGpu(gpuPath)
            DispatchQueue.main.async {
                applyReconciled(actualCores: actualCores,
                                actualGpuMode: gpu.mode,
                                actualFanForced: gpu.fanForced,
                                initialRevision: initialRevision)
            }
        }
    }

    nonisolated private static func applyReconciled(actualCores: Int?,
                                                    actualGpuMode: Int?,
                                                    actualFanForced: Bool?,
                                                    initialRevision: Int) {
        let current = YadraStateStore.shared.read()
        // Не перезаписываем состояние, если пользователь уже успел
        // что-то изменить через помощник.
        guard current.revision == initialRevision, !current.restore else { return }
        var updated = current
        var changed = false
        if let actualCores, updated.cores != actualCores {
            updated.cores = actualCores
            changed = true
        }
        if let actualGpuMode, updated.gpuMode != actualGpuMode {
            updated.gpuMode = actualGpuMode
            changed = true
        }
        if let actualFanForced {
            var mode = updated.fanMode
            if !actualFanForced {
                mode = "auto"
            } else if mode != "curve" && mode != "max" {
                mode = "max"
            }
            if updated.fanMode != mode {
                updated.fanMode = mode
                changed = true
            }
        }
        if changed {
            updated.restore = false
            YadraStateStore.shared.write(updated)
        }
    }

    // MARK: Вспомогательное

    nonisolated private static func stageInstaller() throws -> String {
        var setupPath = ""
        for name in ["yadrasetup", "yadrad", "corectl", "turboctl"] {
            guard let source = Bundle.main.url(forResource: name, withExtension: nil) else {
                throw PrivilegedSessionError(message: L("В приложении не найден компонент \(name).",
                                                        "The bundled \(name) component is missing."))
            }
            let staged = try PrivilegedRunner.stageHelper(named: name, from: source.path)
            if name == "yadrasetup" {
                setupPath = staged
            }
        }
        guard let resources = Bundle.main.resourceURL else {
            throw PrivilegedSessionError(message: L("Не найден каталог ресурсов приложения.",
                                                    "The app resources directory is missing."))
        }
        let kext = resources.appendingPathComponent("DisableTurboBoost.64bits.kext")
        _ = try PrivilegedRunner.stageDirectory(named: "DisableTurboBoost.64bits.kext", from: kext.path)
        return setupPath
    }

    /// PID процесса, запущенного агентом входа local.yadra.app (если он есть).
    nonisolated private static func launchAgentPID(uid: uid_t) -> pid_t? {
        let output = runProcess(path: "/bin/launchctl", args: ["print", "gui/\(uid)/local.yadra.app"])
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("pid = ") {
                return pid_t(line.dropFirst("pid = ".count).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    nonisolated private static func installLoginAgent() throws {
        let fm = FileManager.default
        guard let executable = Bundle.main.executableURL?.path else {
            throw PrivilegedSessionError(message: L("Не удалось определить путь к приложению.",
                                                    "Couldn’t locate the app executable."))
        }
        let agentsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        let plistURL = agentsDir.appendingPathComponent("local.yadra.app.plist")

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>local.yadra.app</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(xmlEscape(executable))</string>
                <string>--autostart</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>LimitLoadToSessionType</key>
            <string>Aqua</string>
        </dict>
        </plist>
        """
        try Data(plist.utf8).write(to: plistURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plistURL.path)

        let uid = getuid()
        // Если приложение уже запущено этим агентом, не делаем bootout:
        // launchd завершил бы текущий процесс. Плист уже обновлён.
        if launchAgentPID(uid: uid) == getpid() {
            return
        }
        _ = runLaunchctl(["bootout", "gui/\(uid)/local.yadra.app"])
        let rc = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
        if rc != 0 {
            _ = runLaunchctl(["bootout", "gui/\(uid)/local.yadra.app"])
            try? fm.removeItem(at: plistURL)
            throw PrivilegedSessionError(message: L("launchctl bootstrap вернул ошибку \(rc).",
                                                    "launchctl bootstrap returned error \(rc)."))
        }
    }

    nonisolated private static func uninstallLoginAgent() {
        let fm = FileManager.default
        let plistURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.yadra.app.plist")
        let uid = getuid()
        if launchAgentPID(uid: uid) != getpid() {
            _ = runLaunchctl(["bootout", "gui/\(uid)/local.yadra.app"])
        }
        try? fm.removeItem(at: plistURL)
    }

    nonisolated private static func runLaunchctl(_ args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    nonisolated private static func runProcess(path: String, args: [String]) -> String {
        ToolRunner.run(path: path, args: args, timeout: 6).1
    }

    nonisolated private static func xmlEscape(_ string: String) -> String {
        var result = string
        result = result.replacingOccurrences(of: "&", with: "&amp;")
        result = result.replacingOccurrences(of: "<", with: "&lt;")
        result = result.replacingOccurrences(of: ">", with: "&gt;")
        result = result.replacingOccurrences(of: "\"", with: "&quot;")
        result = result.replacingOccurrences(of: "'", with: "&apos;")
        return result
    }

    nonisolated private static func extractError(from output: String) -> String? {
        guard let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["error"] as? String else {
            return nil
        }
        // Ошибки yadrasetup приходят на русском — переводим известные для английского UI.
        let english: [String: String] = [
            "Во временной папке нет компонентов yadrad/corectl": "Missing yadrad/corectl components in the temporary folder.",
            "Во временной папке нет установщика yadrasetup": "Missing the yadrasetup installer in the temporary folder.",
            "Папка состояния приложения не найдена": "The app state folder was not found.",
            "Не удалось создать /Library/PrivilegedHelperTools/yadra": "Couldn’t create /Library/PrivilegedHelperTools/yadra.",
            "Не удалось выставить права на папку помощника": "Couldn’t set permissions on the helper folder.",
            "Не удалось установить yadrad": "Couldn’t install yadrad.",
            "Не удалось установить corectl": "Couldn’t install corectl.",
            "Не удалось установить yadrasetup": "Couldn’t install yadrasetup.",
            "Не удалось записать LaunchDaemon plist": "Couldn’t write the LaunchDaemon plist.",
            "launchctl bootstrap не смог загрузить фоновый помощник": "launchctl bootstrap couldn’t load the background helper.",
            "Требуются права администратора": "Administrator privileges are required."
        ]
        if let en = english[raw] {
            return L(raw, en)
        }
        return raw
    }
}
