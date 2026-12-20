import AppKit
import Combine
import Foundation

/// Окно настроек для совместимого интерфейса AppKit (macOS 10.15–12).
@MainActor
final class SettingsWindowController: NSWindowController {
    let coreModel: CoreModel
    let gpuModel: GpuModel
    let fanModel: FanModel
    private let launchManager = LaunchManager.shared
    private let profile = HardwareProfile.shared
    private var cancellables = Set<AnyCancellable>()
    private var lastSignature = ""
    private var contentRoot: NSView!

    init(coreModel: CoreModel, gpuModel: GpuModel, fanModel: FanModel) {
        self.coreModel = coreModel
        self.gpuModel = gpuModel
        self.fanModel = fanModel
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 620),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = L("Настройки", "Settings")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildContent()
        observe()
        reload(force: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func observe() {
        for pub in [launchManager.objectWillChange.eraseToAnyPublisher(),
                    LanguageManager.shared.objectWillChange.eraseToAnyPublisher(),
                    UpdateManager.shared.objectWillChange.eraseToAnyPublisher()] {
            pub.sink { [weak self] _ in
                DispatchQueue.main.async { self?.reload() }
            }
            .store(in: &cancellables)
        }
    }

    private func buildContent() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 620))
        root.wantsLayer = true
        root.layer?.backgroundColor = UITheme.pageBackground.cgColor
        window?.contentView = root
        contentRoot = root
    }

    func show() {
        reload(force: true)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private var restoreSubtitle: String {
        var ruParts: [String] = []
        var enParts: [String] = []
        if profile.coreTabVisible { ruParts.append("ядра"); enParts.append("cores") }
        if profile.gpuTabVisible { ruParts.append("графику"); enParts.append("graphics") }
        if profile.fanTabVisible { ruParts.append("вентиляторы"); enParts.append("fans") }
        if ruParts.isEmpty {
            return L("Автозапуск приложения при входе в систему", "Launch the app at login")
        }
        return L("Восстанавливать " + ruParts.joined(separator: ", "),
                 "Restore " + enParts.joined(separator: ", "))
    }

    private var accessDescription: String {
        switch launchManager.accessMode {
        case .askPassword:
            return L("Пароль администратора запрашивается при каждом изменении ядер, режима графики или вентиляторов. "
                     + "Фоновый помощник и автозапуск с восстановлением настроек не используются.",
                     "An administrator password is requested for every change to cores, graphics mode, or fans. "
                     + "The background helper and launch-at-login restore are not used.")
        case .helper:
            return L("Пароль запрашивается один раз при включении доступа. Дальше ядра, графика и вентиляторы "
                     + "меняются без пароля через фоновый помощник.",
                     "The password is requested once when access is enabled. After that, cores, graphics, and fans "
                     + "are changed without a password via the background helper.")
        }
    }

    private func reload(force: Bool = false) {
        let lang = LanguageManager.shared.isEnglish ? "en" : "ru"
        let upd = UpdateManager.shared
        let sig = [
            launchManager.accessMode.rawValue, "\(launchManager.isBusy)",
            "\(launchManager.helperInstalled)", "\(launchManager.loginAgentInstalled)",
            "\(launchManager.restoreEnabled)", storedShowInDock() ? "1" : "0", lang,
            "\(profile.hasAnyControl)", "\(profile.coreTabVisible)", "\(profile.gpuTabVisible)",
            "\(profile.fanTabVisible)", upd.autoCheck ? "1" : "0", "\(upd.isChecking)",
            "\(upd.isDownloading)", upd.availableUpdate?.version ?? "-",
            upd.statusMessage ?? "-", upd.errorMessage ?? "-",
        ].joined(separator: "|")
        if !force && sig == lastSignature { return }
        lastSignature = sig
        rebuild()
    }

    private func rebuild() {
        contentRoot.subviews.forEach { $0.removeFromSuperview() }
        contentRoot.layer?.backgroundColor = UITheme.pageBackground.cgColor

        let outer = makeStack(.vertical, spacing: 0)
        pinToEdges(outer, in: contentRoot)

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 56).isActive = true
        let title = makeLabel(L("Настройки", "Settings"), font: UITheme.font(17, .semibold))
        let done = NSButton(title: L("Готово", "Done"), target: self, action: #selector(doneTapped))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)
        header.addSubview(done)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20),
            title.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -12),
            done.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -20),
            done.centerYAnchor.constraint(equalTo: title.centerYAnchor),
        ])
        outer.addArrangedSubview(header)
        outer.addArrangedSubview(makeSeparatorLine())

        let form = makeStack(.vertical, spacing: 18)
        let formWrap = NSView()
        formWrap.translatesAutoresizingMaskIntoConstraints = false
        formWrap.addSubview(form)
        NSLayoutConstraint.activate([
            form.leadingAnchor.constraint(equalTo: formWrap.leadingAnchor, constant: 20),
            form.trailingAnchor.constraint(equalTo: formWrap.trailingAnchor, constant: -20),
            form.topAnchor.constraint(equalTo: formWrap.topAnchor, constant: 16),
            form.bottomAnchor.constraint(lessThanOrEqualTo: formWrap.bottomAnchor, constant: -16),
        ])
        outer.addArrangedSubview(formWrap)

        // Доступ
        let accessStack = makeStack(.vertical, spacing: 6)
        accessStack.addArrangedSubview(makeLabel(L("Доступ к настройкам", "Settings access"),
                                                 font: UITheme.font(13.5, .semibold)))
        let accessCard = CardView()
        accessCard.translatesAutoresizingMaskIntoConstraints = false
        let accessInner = makeStack(.vertical, spacing: 4)
        pinToEdges(accessInner, in: accessCard, insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
        let ask = NSButton(radioButtonWithTitle: L("Спрашивать пароль при каждом изменении",
                                                  "Ask for password on every change"),
                           target: self, action: #selector(accessRadioChanged(_:)))
        ask.tag = 0
        ask.state = launchManager.accessMode == .askPassword ? .on : .off
        ask.isEnabled = !launchManager.isBusy
        ask.translatesAutoresizingMaskIntoConstraints = false
        let helper = NSButton(radioButtonWithTitle: L("Дать доступ программе (без пароля)",
                                                     "Grant access to the app (no password)"),
                              target: self, action: #selector(accessRadioChanged(_:)))
        helper.tag = 1
        helper.state = launchManager.accessMode == .helper ? .on : .off
        helper.isEnabled = !launchManager.isBusy
        helper.translatesAutoresizingMaskIntoConstraints = false
        accessInner.addArrangedSubview(ask)
        accessInner.addArrangedSubview(helper)
        if launchManager.isBusy {
            let busyRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            let spinner = makeProgressIndicator()
            spinner.startAnimation(nil)
            busyRow.addArrangedSubview(spinner)
            busyRow.addArrangedSubview(makeLabel(L("Применяем…", "Applying…"),
                                                 font: UITheme.font(11), color: UITheme.secondaryText))
            accessInner.addArrangedSubview(busyRow)
        }
        accessStack.addArrangedSubview(accessCard)
        accessStack.addArrangedSubview(makeLabel(accessDescription, font: UITheme.font(11.5),
                                                 color: UITheme.secondaryText, alignment: .center, wraps: true))
        form.addArrangedSubview(accessStack)

        // Общие
        let generalStack = makeStack(.vertical, spacing: 6)
        generalStack.addArrangedSubview(makeLabel(L("Общие", "General"), font: UITheme.font(13.5, .semibold)))
        let generalCard = CardView()
        generalCard.translatesAutoresizingMaskIntoConstraints = false
        let gInner = makeStack(.vertical, spacing: 0)
        pinToEdges(gInner, in: generalCard)

        let langRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        langRow.addArrangedSubview(makeLabel(L("Язык", "Language")))
        langRow.addArrangedSubview(makeSpacer())
        langRow.addArrangedSubview(makeLabel("Русский", color: LanguageManager.shared.isEnglish ? UITheme.secondaryText : NSColor.labelColor))
        let sw = NSSwitch()
        sw.state = LanguageManager.shared.isEnglish ? .on : .off
        sw.target = self
        sw.action = #selector(languageSwitchChanged(_:))
        sw.translatesAutoresizingMaskIntoConstraints = false
        langRow.addArrangedSubview(sw)
        langRow.addArrangedSubview(makeLabel("English", color: LanguageManager.shared.isEnglish ? NSColor.labelColor : UITheme.secondaryText))
        gInner.addArrangedSubview(insetRow(langRow, h: 14, v: 9))
        gInner.addArrangedSubview(insetSeparator())

        let dockRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        dockRow.addArrangedSubview(makeLabel(L("Показывать в Dock", "Show in Dock")))
        dockRow.addArrangedSubview(makeSpacer())
        let dsw = NSSwitch()
        dsw.state = storedShowInDock() ? .on : .off
        dsw.target = self
        dsw.action = #selector(dockSwitchChanged(_:))
        dsw.translatesAutoresizingMaskIntoConstraints = false
        dockRow.addArrangedSubview(dsw)
        gInner.addArrangedSubview(insetRow(dockRow, h: 14, v: 9))

        if profile.hasAnyControl {
            gInner.addArrangedSubview(insetSeparator())
            let loginRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            let loginText = makeStack(.vertical, spacing: 1, alignment: .leading)
            loginText.addArrangedSubview(makeLabel(L("Запускать вместе с macOS", "Launch at login")))
            loginText.addArrangedSubview(makeLabel(restoreSubtitle, font: UITheme.font(11), color: UITheme.secondaryText))
            loginRow.addArrangedSubview(loginText)
            loginRow.addArrangedSubview(makeSpacer())
            if launchManager.isBusy {
                let p = makeProgressIndicator()
                p.startAnimation(nil)
                loginRow.addArrangedSubview(p)
            }
            let lsw = NSSwitch()
            lsw.state = launchManager.restoreEnabled ? .on : .off
            lsw.target = self
            lsw.action = #selector(loginSwitchChanged(_:))
            lsw.isEnabled = !launchManager.isBusy && launchManager.accessMode == .helper
            lsw.translatesAutoresizingMaskIntoConstraints = false
            loginRow.addArrangedSubview(lsw)
            gInner.addArrangedSubview(insetRow(loginRow, h: 14, v: 9))
            if launchManager.accessMode != .helper {
                let note = makeLabel(L("Доступно при выбранном «Дать доступ программе».",
                                       "Available when “Grant access to the app” is selected."),
                                     font: UITheme.font(11), color: UITheme.secondaryText, wraps: true)
                let noteWrap = NSView()
                noteWrap.translatesAutoresizingMaskIntoConstraints = false
                noteWrap.addSubview(note)
                NSLayoutConstraint.activate([
                    note.leadingAnchor.constraint(equalTo: noteWrap.leadingAnchor, constant: 14),
                    note.trailingAnchor.constraint(equalTo: noteWrap.trailingAnchor, constant: -14),
                    note.topAnchor.constraint(equalTo: noteWrap.topAnchor),
                    note.bottomAnchor.constraint(equalTo: noteWrap.bottomAnchor, constant: -10),
                ])
                gInner.addArrangedSubview(noteWrap)
            }
        }
        generalStack.addArrangedSubview(generalCard)
        form.addArrangedSubview(generalStack)

        // Обновления
        let upd = UpdateManager.shared
        let updateStack = makeStack(.vertical, spacing: 6)
        updateStack.addArrangedSubview(makeLabel(L("Обновления", "Updates"), font: UITheme.font(13.5, .semibold)))
        let updateCard = CardView()
        updateCard.translatesAutoresizingMaskIntoConstraints = false
        let uInner = makeStack(.vertical, spacing: 0)
        pinToEdges(uInner, in: updateCard)

        let verRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        verRow.addArrangedSubview(makeLabel(L("Установленная версия", "Installed version")))
        verRow.addArrangedSubview(makeSpacer())
        verRow.addArrangedSubview(makeLabel(upd.currentVersionText, font: UITheme.monoFont(13),
                                            color: UITheme.secondaryText, alignment: .right))
        uInner.addArrangedSubview(insetRow(verRow, h: 14, v: 8))
        uInner.addArrangedSubview(insetSeparator())

        let autoRow = makeStack(.horizontal, spacing: 8, alignment: .centerY)
        autoRow.addArrangedSubview(makeLabel(L("Проверять обновления автоматически",
                                               "Check for updates automatically")))
        autoRow.addArrangedSubview(makeSpacer())
        let asw = NSSwitch()
        asw.state = upd.autoCheck ? .on : .off
        asw.target = self
        asw.action = #selector(autoUpdateSwitchChanged(_:))
        asw.translatesAutoresizingMaskIntoConstraints = false
        autoRow.addArrangedSubview(asw)
        uInner.addArrangedSubview(insetRow(autoRow, h: 14, v: 8))
        uInner.addArrangedSubview(insetSeparator())

        if let info = upd.availableUpdate {
            let infoStack = makeStack(.vertical, spacing: 4, alignment: .leading)
            infoStack.addArrangedSubview(makeLabel(L("Доступна версия \(info.version)",
                                                     "Version \(info.version) is available"),
                                                   font: UITheme.font(13, .medium)))
            if !info.notes.isEmpty {
                let notes = makeLabel(info.notes, font: UITheme.font(11), color: UITheme.secondaryText, wraps: true)
                notes.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                infoStack.addArrangedSubview(notes)
            }
            let row = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            let btn = makeProminentButton(upd.isDownloading ? L("Загрузка…", "Downloading…")
                                                            : L("Скачать и установить", "Download & install"),
                                          target: self, action: #selector(downloadUpdateTapped))
            btn.isEnabled = !upd.isDownloading
            row.addArrangedSubview(btn)
            if upd.isDownloading {
                let p = makeProgressIndicator()
                p.startAnimation(nil)
                row.addArrangedSubview(p)
            }
            row.addArrangedSubview(makeSpacer())
            infoStack.addArrangedSubview(row)
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(infoStack)
            NSLayoutConstraint.activate([
                infoStack.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                infoStack.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
                infoStack.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 8),
                infoStack.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -8),
            ])
            uInner.addArrangedSubview(wrap)
        } else {
            let row = makeStack(.horizontal, spacing: 8, alignment: .centerY)
            let btn = makeBorderedButton(upd.isChecking ? L("Проверка…", "Checking…")
                                                        : L("Проверить обновления", "Check for updates"),
                                         target: self, action: #selector(checkUpdatesTapped))
            btn.isEnabled = !upd.isChecking && !upd.isDownloading
            row.addArrangedSubview(btn)
            if upd.isChecking {
                let p = makeProgressIndicator()
                p.startAnimation(nil)
                row.addArrangedSubview(p)
            }
            row.addArrangedSubview(makeSpacer())
            uInner.addArrangedSubview(insetRow(row, h: 14, v: 8))
            if let status = upd.statusMessage {
                let wrap = NSView()
                wrap.translatesAutoresizingMaskIntoConstraints = false
                let l = makeLabel(status, font: UITheme.font(11), color: UITheme.secondaryText, wraps: true)
                wrap.addSubview(l)
                NSLayoutConstraint.activate([
                    l.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                    l.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
                    l.topAnchor.constraint(equalTo: wrap.topAnchor),
                    l.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -8),
                ])
                uInner.addArrangedSubview(wrap)
            }
        }
        if let error = upd.errorMessage {
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            let l = makeLabel(error, font: UITheme.font(11), color: NSColor.systemRed, wraps: true)
            wrap.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                l.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
                l.topAnchor.constraint(equalTo: wrap.topAnchor),
                l.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -8),
            ])
            uInner.addArrangedSubview(wrap)
        }
        updateStack.addArrangedSubview(updateCard)
        form.addArrangedSubview(updateStack)
    }

    @objc private func checkUpdatesTapped() {
        UpdateManager.shared.checkForUpdates()
    }

    @objc private func downloadUpdateTapped() {
        UpdateManager.shared.downloadAndInstall()
    }

    @objc private func autoUpdateSwitchChanged(_ sender: NSSwitch) {
        UpdateManager.shared.autoCheck = sender.state == .on
    }

    private func insetSeparator() -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let line = SeparatorLine()
        wrap.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
            line.topAnchor.constraint(equalTo: wrap.topAnchor),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    private func insetRow(_ row: NSStackView, h: CGFloat, v: CGFloat) -> NSView {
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

    @objc private func doneTapped() { window?.close() }

    @objc private func accessRadioChanged(_ sender: NSButton) {
        let mode: AccessMode = sender.tag == 0 ? .askPassword : .helper
        guard mode != launchManager.accessMode || (mode == .helper && !launchManager.helperInstalled) else {
            reload(force: true)
            return
        }
        launchManager.setAccessMode(mode, coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
    }

    @objc private func languageSwitchChanged(_ sender: NSSwitch) {
        LanguageManager.shared.isEnglish = sender.state == .on
    }

    @objc private func dockSwitchChanged(_ sender: NSSwitch) {
        let show = sender.state == .on
        UserDefaults.standard.set(show, forKey: showInDockDefaultsKey)
        NSApp.setActivationPolicy(show ? .regular : .accessory)
        if show { NSApp.activate(ignoringOtherApps: true) }
    }

    @objc private func loginSwitchChanged(_ sender: NSSwitch) {
        launchManager.setRestoreEnabled(sender.state == .on, coreModel: coreModel,
                                        gpuModel: gpuModel, fanModel: fanModel)
    }
}
