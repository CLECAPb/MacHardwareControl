import SwiftUI
import AppKit
import UniformTypeIdentifiers

@available(macOS 13.0, *)
struct TurboControlSection: View {
    @ObservedObject private var turbo = TurboModel.shared
    @ObservedObject private var language = LanguageManager.shared
    @State private var showAutomation = false

    var body: some View {
        Group {
            Section {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(turbo.isEnabledForUI ? Color.orange : Color.secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle().fill((turbo.isEnabledForUI ? Color.orange : Color.secondary).opacity(0.15))
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Turbo Boost")
                                .font(.body.weight(.medium))
                            Text(turbo.statusTitle)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(turbo.isEnabledForUI ? Color.orange : Color.secondary)
                        }
                        Text(turbo.speedAndTempText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 8)
                    if turbo.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Toggle("", isOn: Binding(
                        get: { turbo.isEnabledForUI },
                        set: { turbo.userSetEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!turbo.isToggleEnabled)
                    .accessibilityLabel(Text("Turbo Boost"))
                }

                if let forced = turbo.forcedOffText {
                    Text(forced)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Text(turbo.automationSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 8)
                    Button(L("Автоматизация…", "Automation…")) {
                        showAutomation = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } header: {
                Text("Turbo Boost")
            } footer: {
                if turbo.status == nil {
                    Text(L("Читаем состояние Turbo Boost…", "Reading Turbo Boost state…"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .alert(item: $turbo.alertInfo) { info in
            Alert(
                title: Text(info.title),
                message: Text(info.message),
                dismissButton: .default(Text(L("Понятно", "OK")))
            )
        }
        .sheet(isPresented: $showAutomation) {
            TurboAutomationView()
        }
    }
}

@available(macOS 13.0, *)
struct TurboAutomationView: View {
    @ObservedObject private var turbo = TurboModel.shared
    @ObservedObject private var launchManager = LaunchManager.shared
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Автоматизация Turbo Boost", "Turbo Boost automation"))
                    .font(.title3.weight(.semibold))
                Spacer()
                Button(L("Готово", "Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Form {
                if launchManager.accessMode != .helper {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.orange)
                            Text(L("Автоматические правила работают без пароля только в режиме «Дать доступ программе (без пароля)» в настройках. Сейчас выбран режим запроса пароля — правила сохраняются, но не применяются автоматически.",
                                   "Automatic rules work without a password only in “Grant access to the app (no password)” mode in Settings. Password-per-change mode is selected now, so rules are saved but not applied automatically."))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                Section {
                    Toggle(isOn: $turbo.applyOnLaunch) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L("Применять выбранное состояние при запуске", "Apply the selected state on launch"))
                            Text(L("В том числе после выхода из сна и перезагрузки приложения",
                                   "Including after sleep and app relaunch"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(L("Автозапуск при входе в систему с восстановлением Turbo Boost настраивается в разделе «Общие» окна настроек (при выбранном постоянном доступе).",
                           "Launch at login with Turbo Boost restore is configured in General settings (with persistent access enabled)."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text(L("Запуск и вход в систему", "Launch & login"))
                }

                Section {
                    Toggle(isOn: $turbo.disableOnBattery) {
                        Text(L("Отключать при работе от батареи", "Disable when running on battery"))
                    }
                    Toggle(isOn: $turbo.lowBatteryEnabled) {
                        HStack(spacing: 6) {
                            Text(L("Отключать при заряде ниже", "Disable when battery is below"))
                            if turbo.lowBatteryEnabled {
                                Text("\(turbo.lowBatteryThreshold) %")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if turbo.lowBatteryEnabled {
                        Stepper(value: $turbo.lowBatteryThreshold, in: 5...95, step: 5) {
                            Text(L("Порог заряда: \(turbo.lowBatteryThreshold) %",
                                   "Battery threshold: \(turbo.lowBatteryThreshold)%"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text(L("Текущее питание", "Power source"))
                        Spacer()
                        Text(powerText)
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                } header: {
                    Text(L("Питание", "Power"))
                }

                Section {
                    Toggle(isOn: $turbo.highTempEnabled) {
                        HStack(spacing: 6) {
                            Text(L("Отключать при температуре CPU выше", "Disable when CPU temperature is above"))
                            if turbo.highTempEnabled {
                                Text("\(turbo.highTempThreshold) °C")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if turbo.highTempEnabled {
                        Stepper(value: $turbo.highTempThreshold, in: 50...100, step: 5) {
                            Text(L("Порог температуры: \(turbo.highTempThreshold) °C",
                                   "Temperature threshold: \(turbo.highTempThreshold) °C"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $turbo.highFanEnabled) {
                        HStack(spacing: 6) {
                            Text(L("Отключать при оборотах вентиляторов выше", "Disable when fan speed is above"))
                            if turbo.highFanEnabled {
                                Text("\(turbo.highFanThreshold) \(L("об/мин", "rpm"))")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if turbo.highFanEnabled {
                        Stepper(value: $turbo.highFanThreshold, in: 2000...6500, step: 100) {
                            Text(L("Порог вентиляторов: \(turbo.highFanThreshold) об/мин",
                                   "Fan threshold: \(turbo.highFanThreshold) rpm"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text(L("Сейчас", "Now"))
                        Spacer()
                        Text(liveText)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .font(.callout)
                } header: {
                    Text(L("Температура и вентиляторы", "Temperature & fans"))
                }

                Section {
                    if turbo.appRules.isEmpty {
                        Text(L("Приложения не выбраны. Добавьте приложение, при запуске которого Turbo Boost будет автоматически включаться или отключаться.",
                               "No apps selected. Add an app that should automatically enable or disable Turbo Boost when launched."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(turbo.appRules) { rule in
                            HStack(spacing: 8) {
                                Text(rule.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Picker("", selection: Binding(
                                    get: { rule.action },
                                    set: { turbo.setAppRuleAction(rule, action: $0) }
                                )) {
                                    Text(L("Отключать Turbo", "Disable Turbo")).tag("disable")
                                    Text(L("Включать Turbo", "Enable Turbo")).tag("enable")
                                }
                                .labelsHidden()
                                .frame(width: 150)
                                Button {
                                    turbo.removeAppRule(rule)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help(L("Удалить правило", "Remove rule"))
                            }
                        }
                    }
                    Button {
                        pickApplications()
                    } label: {
                        Label(L("Добавить приложение…", "Add application…"), systemImage: "plus")
                    }
                } header: {
                    Text(L("Приложения", "Applications"))
                } footer: {
                    Text(L("Правило срабатывает в момент запуска выбранного приложения, пока Hardware Control открыт.",
                           "The rule triggers when the selected application launches while Hardware Control is running."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: 640)
    }

    private var powerText: String {
        var parts: [String] = [turbo.onBattery ? L("от батареи", "on battery") : L("от сети", "plugged in")]
        if let p = turbo.batteryPercent {
            parts.append("\(p) %")
        }
        return parts.joined(separator: " · ")
    }

    private var liveText: String {
        var parts: [String] = []
        if let t = turbo.cpuTempC {
            parts.append(String(format: "%.0f °C", t))
        }
        if let r = turbo.maxFanRPM {
            parts.append("\(r) \(L("об/мин", "rpm"))")
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func pickApplications() {
        let panel = NSOpenPanel()
        panel.title = L("Выберите приложения", "Choose applications")
        panel.prompt = L("Добавить", "Add")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        if panel.runModal() == .OK {
            for url in panel.urls {
                turbo.addAppRule(url: url)
            }
        }
    }
}
