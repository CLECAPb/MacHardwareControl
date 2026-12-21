import Foundation
import AppKit
import Combine

struct CoreStatus: Decodable, Equatable, Sendable {
    let max_cores: Int
    let max_threads: Int
    let threads_per_core: Int
    let active_cores: Int
    let active_threads: Int
    let l3_cache_mb: Int?
    let smt_sysctl: Int
    let supported: Bool
}

private struct CoreApplyResponse: Decodable, Sendable {
    let ok: Bool
    let error: String?
    let status: CoreStatus?
}

struct AlertInfo: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
final class CoreModel: ObservableObject {
    @Published private(set) var status: CoreStatus?
    @Published private(set) var targetCores: Int = 0
    @Published private(set) var isBusy = false
    @Published var alertInfo: AlertInfo?

    private let helperURL: URL?
    private var hasLoadedOnce = false
    private var userSelectedTarget = false
    private var refreshTimer: Timer?
    private let refreshQueue = DispatchQueue(label: "local.yadra.refresh", qos: .utility)
    private var refreshInFlight = false
    private var wakeObserver: NSObjectProtocol?

    init() {
        helperURL = Bundle.main.url(forResource: "corectl", withExtension: nil)
    }

    deinit {
        refreshTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard refreshTimer == nil else { return }
        refresh(initial: true)

        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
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
                // После пробуждения помощник возвращает выбранное число ядер
                // в течение первой секунды — обновляем интерфейс несколько раз.
                self?.refresh(initial: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    Task { @MainActor in self?.refresh(initial: false) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                    Task { @MainActor in self?.refresh(initial: false) }
                }
            }
        }
    }

    // MARK: - Derived state

    var targetThreads: Int {
        guard let st = status else { return 0 }
        return targetCores * st.threads_per_core
    }

    var isApplied: Bool {
        guard let st = status else { return false }
        return st.active_cores == targetCores &&
               st.active_threads == targetCores * st.threads_per_core
    }

    var isFullPower: Bool {
        guard let st = status else { return false }
        return st.active_cores >= st.max_cores && st.active_threads >= st.max_threads
    }

    var canReset: Bool {
        guard let st = status else { return false }
        return !isFullPower && !isBusy && st.supported
    }

    var canApply: Bool {
        guard let st = status else { return false }
        return !isApplied && !isBusy && st.supported
    }

    // MARK: - User actions

    func selectTarget(_ cores: Int) {
        guard !isBusy, let st = status, st.supported else { return }
        let clamped = max(1, min(cores, st.max_cores))
        targetCores = clamped
        userSelectedTarget = true
    }

    func resetAll() {
        guard let st = status, canReset else { return }
        apply(target: st.max_cores)
    }

    /// Применение числа ядер из верхней панели (без промежуточного выбора в окне).
    func applyCores(_ cores: Int) {
        guard !isBusy, let st = status, st.supported, cores >= 1, cores <= st.max_cores else { return }
        if st.active_cores == cores && st.active_threads == cores * st.threads_per_core {
            // Режим уже действует — просто синхронизируем выбор в окне, без запроса пароля.
            targetCores = cores
            userSelectedTarget = true
            return
        }
        apply(target: cores)
    }

    func apply(target: Int? = nil) {
        guard !isBusy, let st = status, st.supported else { return }
        let desired = max(1, min(target ?? targetCores, st.max_cores))

        if desired == targetCores {
            let already = st.active_cores == desired &&
                          st.active_threads == desired * st.threads_per_core
            if already { return }
        }

        // Режим «Дать доступ программе»: фоновый помощник применяет число
        // ядер без запроса пароля (через state.conf).
        if LaunchManager.shared.accessMode == .helper {
            if LaunchManager.shared.helperUsable {
                applyViaDaemon(desired)
                return
            }
            isBusy = true
            alertInfo = nil
            LaunchManager.shared.installHelperIfNeeded { [weak self] success, canceled, message in
                guard let self else { return }
                self.isBusy = false
                if success {
                    self.applyViaDaemon(desired)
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
        applyWithPassword(desired)
    }

    private func applyWithPassword(_ desired: Int) {
        guard let helperURL else {
            alertInfo = AlertInfo(
                title: L("Не удалось изменить число ядер", "Couldn’t change core count"),
                message: L("В приложении не найден компонент corectl.", "The bundled corectl component is missing.")
            )
            return
        }
        isBusy = true
        alertInfo = nil
        let sourcePath = helperURL.path
        let prompt = L("«Hardware Control» хочет изменить число активных ядер процессора. "
                       + "Введите пароль администратора, чтобы продолжить.",
                       "Hardware Control wants to change the number of active CPU cores. "
                       + "Enter your administrator password to continue.")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var stagedPath = ""
            var stageError: String?
            do {
                stagedPath = try PrivilegedRunner.stageHelper(named: "corectl", from: sourcePath)
            } catch {
                stageError = L("Не удалось подготовить помощник: ", "Couldn’t prepare the helper: ") + error.localizedDescription
            }

            var result: PrivilegedRunner.Result?
            if stageError == nil {
                result = PrivilegedRunner.run(
                    toolPath: stagedPath,
                    args: ["set", String(desired), "--json"],
                    prompt: prompt
                )
            }

            let output = result?.output
            let decoded: CoreApplyResponse?
            if let output {
                decoded = try? JSONDecoder().decode(CoreApplyResponse.self, from: Data(output.utf8))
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
                                          : L("Не удалось изменить число ядер", "Couldn’t change core count"),
                        message: result.error ?? L("Неизвестная ошибка.", "Unknown error.")
                    )
                    return
                }
                guard let resp = decoded else {
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось изменить число ядер", "Couldn’t change core count"),
                        message: L("Помощник вернул неожиданный ответ.", "The helper returned an unexpected response.")
                            + " " + (output ?? "")
                    )
                    return
                }
                if resp.ok, let newStatus = resp.status {
                    self.status = newStatus
                    self.targetCores = desired
                    self.userSelectedTarget = true
                    self.hasLoadedOnce = true
                } else {
                    self.alertInfo = AlertInfo(
                        title: L("Не удалось изменить число ядер", "Couldn’t change core count"),
                        message: resp.error ?? L("Не удалось изменить число ядер.", "Couldn’t change the core count.")
                    )
                    self.refresh(initial: false)
                }
            }
        }
    }

    private func applyViaDaemon(_ desired: Int) {
        targetCores = desired
        userSelectedTarget = true
        isBusy = true
        alertInfo = nil
        YadraStateStore.shared.updateCores(desired)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self else { return }
            self.isBusy = false
            self.refresh(initial: false)
        }
    }

    // MARK: - Status refresh

    func refresh(initial: Bool = false) {
        guard !isBusy, !refreshInFlight, let helperURL else { return }
        refreshInFlight = true
        let path = helperURL.path

        refreshQueue.async { [weak self] in
            let (_, output) = CoreModel.runProcess(path: path, args: ["status", "--json"])
            let decoded = try? JSONDecoder().decode(CoreStatus.self, from: Data(output.utf8))

            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                guard let st = decoded else {
                    if initial && self.status == nil && self.alertInfo == nil {
                        self.alertInfo = AlertInfo(
                            title: L("Не удалось прочитать состояние", "Couldn’t read state"),
                            message: L("Внутри приложения не найден или не запускается помощник corectl.",
                                       "The bundled corectl helper is missing or failed to launch.")
                        )
                    }
                    return
                }
                self.status = st
                if !self.hasLoadedOnce {
                    self.hasLoadedOnce = true
                }
                if !self.userSelectedTarget {
                    self.targetCores = max(1, min(st.active_cores, st.max_cores))
                }
            }
        }
    }

    // MARK: - Helper process

    nonisolated private static func runProcess(path: String, args: [String]) -> (Int32, String) {
        ToolRunner.run(path: path, args: args, timeout: 6)
    }
}
