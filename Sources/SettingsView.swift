import SwiftUI
import AppKit

/// Состояние панели настроек (шестерёнка): открывается поверх единственного окна.
@MainActor
@available(macOS 13.0, *)
final class SettingsPanel: ObservableObject {
    static let shared = SettingsPanel()
    @Published var isPresented = false

    private init() {}
}

@available(macOS 13.0, *)
struct SettingsView: View {
    @ObservedObject var coreModel: CoreModel
    @ObservedObject var gpuModel: GpuModel
    @ObservedObject var fanModel: FanModel
    @ObservedObject private var language = LanguageManager.shared
    @ObservedObject private var launchManager = LaunchManager.shared
    @ObservedObject private var updates = UpdateManager.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage(showInDockDefaultsKey) private var showInDock = true
    private let profile = HardwareProfile.shared

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private var dockBinding: Binding<Bool> {
        Binding(
            get: { showInDock },
            set: { newValue in
                showInDock = newValue
                NSApp.setActivationPolicy(newValue ? .regular : .accessory)
                if newValue {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        )
    }

    private var restoreBinding: Binding<Bool> {
        Binding(
            get: { launchManager.restoreEnabled },
            set: { newValue in
                launchManager.setRestoreEnabled(
                    newValue,
                    coreModel: coreModel,
                    gpuModel: gpuModel,
                    fanModel: fanModel
                )
            }
        )
    }

    private var restoreSubtitle: String {
        var ruParts: [String] = []
        var enParts: [String] = []
        if profile.coreTabVisible {
            ruParts.append("ядра")
            enParts.append("cores")
        }
        if profile.gpuTabVisible {
            ruParts.append("графику")
            enParts.append("graphics")
        }
        if profile.fanTabVisible {
            ruParts.append("вентиляторы")
            enParts.append("fans")
        }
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

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Настройки", "Settings"))
                    .font(.title3.weight(.semibold))
                Spacer()
                Button(L("Готово", "Done")) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Form {
                Section {
                    Picker(L("Доступ", "Access"), selection: Binding(
                        get: { launchManager.accessMode },
                        set: { newMode in
                            launchManager.setAccessMode(
                                newMode,
                                coreModel: coreModel,
                                gpuModel: gpuModel,
                                fanModel: fanModel
                            )
                        }
                    )) {
                        Text(L("Спрашивать пароль при каждом изменении",
                               "Ask for password on every change"))
                            .tag(AccessMode.askPassword)
                        Text(L("Дать доступ программе (без пароля)",
                               "Grant access to the app (no password)"))
                            .tag(AccessMode.helper)
                    }
                    .pickerStyle(.radioGroup)
                    .disabled(launchManager.isBusy)

                    if launchManager.isBusy {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("Применяем…", "Applying…"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(L("Доступ к настройкам", "Settings access"))
                } footer: {
                    Text(accessDescription)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section {
                    HStack(spacing: 8) {
                        Text(L("Язык", "Language"))
                        Spacer(minLength: 8)
                        Text("Русский")
                            .foregroundStyle(language.isEnglish ? Color.secondary : Color.primary)
                        Toggle("", isOn: Binding(
                            get: { language.isEnglish },
                            set: { language.isEnglish = $0 }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .accessibilityLabel(Text(L("Английский язык", "English language")))
                        Text("English")
                            .foregroundStyle(language.isEnglish ? Color.primary : Color.secondary)
                    }

                    HStack(spacing: 8) {
                        Text(L("Показывать в Dock", "Show in Dock"))
                        Spacer(minLength: 8)
                        Toggle("", isOn: dockBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    if profile.hasAnyControl {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(L("Запускать вместе с macOS", "Launch at login"))
                                Text(restoreSubtitle)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            Spacer(minLength: 8)
                            if launchManager.isBusy {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Toggle("", isOn: restoreBinding)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .disabled(launchManager.isBusy || launchManager.accessMode != .helper)
                        }
                        if launchManager.accessMode != .helper {
                            Text(L("Доступно при выбранном «Дать доступ программе».",
                                   "Available when “Grant access to the app” is selected."))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(L("Общие", "General"))
                }

                Section {
                    HStack(spacing: 8) {
                        Text(L("Установленная версия", "Installed version"))
                        Spacer(minLength: 8)
                        Text(updates.currentVersionText)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L("Проверять обновления автоматически",
                                   "Check for updates automatically"))
                            if let date = updates.lastChecked {
                                Text(L("Последняя проверка: ", "Last checked: ") + Self.timeFormatter.string(from: date))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: $updates.autoCheck)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    if let info = updates.availableUpdate {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("Доступна версия \(info.version)",
                                   "Version \(info.version) is available"))
                                .font(.body.weight(.medium))
                            if !info.notes.isEmpty {
                                Text(info.notes)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: 8) {
                                Button(updates.isDownloading
                                       ? L("Загрузка…", "Downloading…")
                                       : L("Скачать и установить", "Download & install")) {
                                    updates.downloadAndInstall()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(updates.isDownloading)
                                if updates.isDownloading {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Button(updates.isChecking
                                   ? L("Проверка…", "Checking…")
                                   : L("Проверить обновления", "Check for updates")) {
                                updates.checkForUpdates()
                            }
                            .disabled(updates.isChecking || updates.isDownloading)
                            if updates.isChecking {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Spacer(minLength: 8)
                        }
                        if let status = updates.statusMessage {
                            Text(status)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let error = updates.errorMessage {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text(L("Обновления", "Updates"))
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 540, height: 600)
        .alert(item: $launchManager.alertInfo) { info in
            Alert(
                title: Text(info.title),
                message: Text(info.message),
                dismissButton: .default(Text(L("Понятно", "OK")))
            )
        }
    }
}
