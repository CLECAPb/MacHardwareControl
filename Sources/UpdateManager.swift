import AppKit
import Combine
import CryptoKit
import Foundation

// MARK: - Манифест обновления

struct UpdateInfo: Codable, Equatable {
    let version: String
    let build: Int
    let url: String
    let sha256: String
    let size: Int?
    let released: String?
    let notes_ru: String?
    let notes_en: String?
    let signature: String

    /// Строка, подписанная Ed25519-ключом разработчика (должна совпадать с release-скриптом).
    var canonicalString: String {
        let nru = notes_ru ?? ""
        let nen = notes_en ?? ""
        let rel = released ?? ""
        let sz = size ?? 0
        return "\(version)\n\(build)\n\(url.lowercased())\n\(sha256.lowercased())\n\(sz)\n\(rel)\n\(nru)\n\(nen)"
    }

    var notes: String {
        if LanguageManager.shared.isEnglish {
            return (notes_en?.isEmpty == false ? notes_en : notes_ru) ?? ""
        }
        return (notes_ru?.isEmpty == false ? notes_ru : notes_en) ?? ""
    }
}

// MARK: - Менеджер обновлений

@MainActor
final class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    static let defaultFeedURL = "http://45.144.178.5/updates/latest.json"
    static let feedOverrideKey = "updateFeedURLV1"
    static let autoCheckKey = "autoCheckUpdatesV1"
    /// Публичный Ed25519-ключ для проверки подписи манифеста.
    static let publicKeyBase64 = "vuXAy3SCYw9fLpu6U1iwKa3xDCQEsiFjdvZy59Wpm08="

    @Published private(set) var isChecking = false
    @Published private(set) var availableUpdate: UpdateInfo?
    @Published private(set) var isDownloading = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastChecked: Date?
    @Published private(set) var lastCheckFailed = false
    @Published var autoCheck: Bool {
        didSet { UserDefaults.standard.set(autoCheck, forKey: Self.autoCheckKey) }
    }

    let currentVersion: String
    let currentBuild: Int

    private var started = false
    private var timer: Timer?
    private var promptedVersion: String?

    private init() {
        let info = Bundle.main.infoDictionary
        currentVersion = (info?["CFBundleShortVersionString"] as? String) ?? "0.0"
        currentBuild = Int((info?["CFBundleVersion"] as? String) ?? "0") ?? 0
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            autoCheck = true
        } else {
            autoCheck = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
    }

    var currentVersionText: String {
        "\(currentVersion) (\(currentBuild))"
    }

    var feedURL: URL {
        let raw = UserDefaults.standard.string(forKey: Self.feedOverrideKey) ?? Self.defaultFeedURL
        return URL(string: raw) ?? URL(string: Self.defaultFeedURL)!
    }

    /// Запускает автоматическую проверку при старте и раз в 6 часов.
    func start() {
        guard !started else { return }
        started = true
        let t = Timer(timeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.autoCheck else { return }
                self.checkForUpdates(automatic: true)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if autoCheck {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, self.autoCheck else { return }
                self.checkForUpdates(automatic: true)
            }
        }
    }

    // MARK: Проверка

    func checkForUpdates(automatic: Bool = false, completion: ((Bool) -> Void)? = nil) {
        guard !isChecking, !isDownloading else {
            completion?(false)
            return
        }
        isChecking = true
        errorMessage = nil
        statusMessage = L("Проверяем обновления…", "Checking for updates…")

        var request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.setValue("HardwareControl/\(currentVersion) (\(currentBuild))", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isChecking = false
                self.lastChecked = Date()
                if let error {
                    self.handleCheckFailure(error.localizedDescription, automatic: automatic)
                    completion?(false)
                    return
                }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), let data else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    self.handleCheckFailure(L("Сервер обновлений вернул ошибку \(code).",
                                              "Update server returned error \(code)."), automatic: automatic)
                    completion?(false)
                    return
                }
                do {
                    let info = try JSONDecoder().decode(UpdateInfo.self, from: data)
                    guard self.verifySignature(info) else {
                        self.handleCheckFailure(L("Подпись манифеста обновления недействительна.",
                                                  "The update manifest signature is invalid."), automatic: automatic)
                        completion?(false)
                        return
                    }
                    self.lastCheckFailed = false
                    if self.isNewer(info) {
                        self.availableUpdate = info
                        self.statusMessage = L("Доступна версия \(info.version).",
                                               "Version \(info.version) is available.")
                        if automatic && self.promptedVersion != info.version {
                            self.promptedVersion = info.version
                            self.promptForUpdate(info)
                        }
                    } else {
                        self.availableUpdate = nil
                        self.statusMessage = L("Установлена последняя версия.",
                                               "You’re running the latest version.")
                    }
                    completion?(true)
                } catch {
                    self.handleCheckFailure(L("Не удалось разобрать ответ сервера обновлений.",
                                              "Couldn’t parse the update server response."), automatic: automatic)
                    completion?(false)
                }
            }
        }
        task.resume()
    }

    private func handleCheckFailure(_ message: String, automatic: Bool) {
        lastCheckFailed = true
        statusMessage = nil
        if automatic {
            errorMessage = nil
        } else {
            errorMessage = message
        }
    }

    private func verifySignature(_ info: UpdateInfo) -> Bool {
        guard let keyData = Data(base64Encoded: Self.publicKeyBase64),
              let sigData = Data(base64Encoded: info.signature),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        return publicKey.isValidSignature(sigData, for: Data(info.canonicalString.utf8))
    }

    private func isNewer(_ info: UpdateInfo) -> Bool {
        let cmp = Self.compareVersions(info.version, currentVersion)
        if cmp != 0 { return cmp > 0 }
        return info.build > currentBuild
    }

    private static func compareVersions(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    private func promptForUpdate(_ info: UpdateInfo) {
        let alert = NSAlert()
        alert.messageText = L("Доступно обновление Hardware Control \(info.version)",
                              "Hardware Control \(info.version) is available")
        var body = info.notes
        if !body.isEmpty { body += "\n\n" }
        body += L("Установить обновление сейчас? Приложение перезапустится.",
                  "Install the update now? The app will relaunch.")
        alert.informativeText = body
        alert.addButton(withTitle: L("Обновить", "Update"))
        alert.addButton(withTitle: L("Позже", "Later"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            downloadAndInstall()
        }
    }

    // MARK: Загрузка и установка

    func downloadAndInstall() {
        guard let info = availableUpdate, !isDownloading, !isChecking else { return }
        guard let url = URL(string: info.url) else {
            errorMessage = L("Некорректная ссылка на обновление.", "Invalid update URL.")
            return
        }
        isDownloading = true
        errorMessage = nil
        statusMessage = L("Скачиваем обновление \(info.version)…", "Downloading update \(info.version)…")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 120)
        request.setValue("HardwareControl/\(currentVersion) (\(currentBuild))", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                DispatchQueue.main.async {
                    self.failInstall(L("Не удалось скачать обновление: ", "Couldn’t download the update: ") + error.localizedDescription)
                }
                return
            }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), let data else {
                DispatchQueue.main.async {
                    self.failInstall(L("Не удалось скачать обновление (ошибка сервера).",
                                       "Couldn’t download the update (server error)."))
                }
                return
            }
            if let expected = info.size, expected > 0, data.count != expected {
                DispatchQueue.main.async {
                    self.failInstall(L("Размер загруженного файла не совпадает.",
                                       "Downloaded file size doesn’t match."))
                }
                return
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest.lowercased() == info.sha256.lowercased() else {
                DispatchQueue.main.async {
                    self.failInstall(L("Контрольная сумма обновления не совпадает.",
                                       "Update checksum doesn’t match."))
                }
                return
            }
            DispatchQueue.main.async {
                self.statusMessage = L("Устанавливаем обновление…", "Installing update…")
            }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try Self.installUpdate(zipData: data, info: info)
                    DispatchQueue.main.async {
                        self.isDownloading = false
                        self.statusMessage = L("Обновление установлено. Перезапуск…",
                                               "Update installed. Relaunching…")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            NSApp.terminate(nil)
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.failInstall(error.localizedDescription)
                    }
                }
            }
        }
        task.resume()
    }

    private func failInstall(_ message: String) {
        isDownloading = false
        statusMessage = nil
        errorMessage = message
    }

    private static func run(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "HardwareControl.Update", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: L("Ошибка установки обновления (код \(p.terminationStatus)).",
                                                                  "Update installation failed (code \(p.terminationStatus)).")])
        }
    }

    private static func installUpdate(zipData: Data, info: UpdateInfo) throws {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let updatesDir = support.appendingPathComponent("HardwareControl/Updates", isDirectory: true)
        try fm.createDirectory(at: updatesDir, withIntermediateDirectories: true)

        let uid = UUID().uuidString
        let zipURL = updatesDir.appendingPathComponent("update-\(uid).zip")
        try zipData.write(to: zipURL, options: .atomic)

        let extractDir = updatesDir.appendingPathComponent("extract-\(uid)", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: zipURL)
            try? fm.removeItem(at: extractDir)
        }
        try run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extractDir.path])

        let items = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)
        guard let newApp = items.first(where: { $0.pathExtension == "app" }) else {
            throw NSError(domain: "HardwareControl.Update", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("В архиве обновления нет приложения.",
                                                                  "The update archive doesn’t contain an app.")])
        }
        // Проверяем версию и подпись нового приложения
        guard let bundle = Bundle(url: newApp),
              let newVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              newVersion == info.version else {
            throw NSError(domain: "HardwareControl.Update", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: L("Версия в архиве не совпадает с манифестом.",
                                                                  "The version in the archive doesn’t match the manifest.")])
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])

        // Куда устанавливаем: на место текущего приложения, иначе в ~/Applications
        let currentApp = Bundle.main.bundleURL
        let fmgr = FileManager.default
        let parent = currentApp.deletingLastPathComponent()
        let targetApp: URL
        if fmgr.isWritableFile(atPath: parent.path) {
            targetApp = currentApp
        } else {
            let appsDir = fmgr.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            try fmgr.createDirectory(at: appsDir, withIntermediateDirectories: true)
            targetApp = appsDir.appendingPathComponent("Hardware Control.app")
        }
        let targetParent = targetApp.deletingLastPathComponent()
        let stagedApp = targetParent.appendingPathComponent(".HardwareControl-update-\(uid).app")
        let backupApp = targetParent.appendingPathComponent(".HardwareControl-backup-\(uid).app")
        try? fmgr.removeItem(at: stagedApp)
        do {
            try run("/usr/bin/ditto", [newApp.path, stagedApp.path])
        } catch {
            try? fmgr.removeItem(at: stagedApp)
            throw error
        }

        let scriptURL = updatesDir.appendingPathComponent("apply-\(uid).sh")
        let script = """
        #!/bin/sh
        PID="$1"; APP="$2"; NEW="$3"; BACKUP="$4"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if [ -e "$APP" ]; then
            mv "$APP" "$BACKUP" || exit 1
        fi
        if ! mv "$NEW" "$APP"; then
            [ -e "$BACKUP" ] && mv "$BACKUP" "$APP"
            exit 1
        fi
        xattr -dr com.apple.quarantine "$APP" 2>/dev/null
        sleep 0.4
        open -n "$APP"
        sleep 2
        rm -rf "$BACKUP"
        rm -f "$0"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fmgr.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path, String(getpid()), targetApp.path, stagedApp.path, backupApp.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}
