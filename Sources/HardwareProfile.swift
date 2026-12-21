import Foundation
import Darwin

/// Определяет возможности конкретного Mac, чтобы показать только нужные разделы:
/// - поддерживается ли отключение ядер (Intel + macOS 15+);
/// - есть ли дискретная видеокарта (для вкладки «Графика» и переключения режима);
/// - есть ли управляемые вентиляторы (SMC-ключи и датчики температуры).
final class HardwareProfile {
    static let shared = HardwareProfile()

    let isAppleSilicon: Bool
    let darwinMajor: Int
    let modelIdentifier: String
    let maxCores: Int
    let maxThreads: Int
    let threadsPerCore: Int

    let coreTabVisible: Bool
    let gpuDevices: [GpuDeviceInfo]
    let hasDiscreteGPU: Bool
    let gpuTabVisible: Bool
    let gpuModeSwitchingSupported: Bool

    let fanCount: Int
    let fansControllable: Bool
    let fanTabVisible: Bool

    /// Теги видимых вкладок: 0 — «Ядра», 1 — «Графика», 2 — «Вентиляторы».
    let availableTabTags: [Int]
    let defaultTab: Int
    let hasAnyControl: Bool
    let availableMenuBarDisplays: [MenuBarDisplay]

    private init() {
        var armFlag: Int32 = 0
        var armSize = MemoryLayout<Int32>.size
        let rosettaArm = sysctlbyname("hw.optional.arm64", &armFlag, &armSize, nil, 0) == 0 && armFlag != 0
        #if arch(arm64)
        let nativeArm = true
        #else
        let nativeArm = false
        #endif
        let appleSilicon = rosettaArm || nativeArm
        isAppleSilicon = appleSilicon

        var uts = utsname()
        uname(&uts)
        let release = withUnsafePointer(to: &uts.release) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
        }
        darwinMajor = Int(release.split(separator: ".").first.map(String.init) ?? "") ?? 0
        modelIdentifier = HardwareProfile.sysctlString("hw.model") ?? "Mac"

        let cores = HardwareProfile.sysctlInt("machdep.cpu.core_count")
            ?? HardwareProfile.sysctlInt("hw.physicalcpu_max") ?? 0
        let threads = HardwareProfile.sysctlInt("machdep.cpu.thread_count")
            ?? HardwareProfile.sysctlInt("hw.logicalcpu_max") ?? 0
        maxCores = max(cores, 0)
        maxThreads = max(threads, 0)
        threadsPerCore = (maxCores > 0 && maxThreads > 0 && maxThreads % maxCores == 0)
            ? maxThreads / maxCores : 0

        // Отключение ядер через XNU processor_exit/start доступно на Intel x86_64 с macOS 15+.
        coreTabVisible = !appleSilicon && darwinMajor >= 24 && maxCores >= 1 && threadsPerCore >= 1

        gpuDevices = loadGpuDevices()
        hasDiscreteGPU = gpuDevices.contains { $0.isDiscrete }
        gpuTabVisible = hasDiscreteGPU

        // Вентиляторы и поддержку pmset gpuswitch определяем по данным gpuctl.
        var detectedFans = 0
        var controllable = false
        var modeSwitch = false
        if let url = Bundle.main.url(forResource: "gpuctl", withExtension: nil) {
            let (_, output) = HardwareProfile.runProcess(path: url.path, args: ["status", "--json"])
            if let data = output.data(using: .utf8),
               let status = try? JSONDecoder().decode(GpuStatus.self, from: data) {
                detectedFans = status.fans.count
                controllable = (status.fans_controllable ?? false) && !appleSilicon
                modeSwitch = status.gpu_mode.battery != nil || status.gpu_mode.ac != nil
            }
        }
        fanCount = detectedFans
        fansControllable = controllable
        fanTabVisible = controllable && detectedFans > 0
        gpuModeSwitchingSupported = hasDiscreteGPU && modeSwitch

        var tabs: [Int] = []
        if coreTabVisible { tabs.append(0) }
        if gpuTabVisible { tabs.append(1) }
        if fanTabVisible { tabs.append(2) }
        availableTabTags = tabs
        defaultTab = tabs.first ?? 0

        hasAnyControl = coreTabVisible || fanTabVisible || gpuModeSwitchingSupported

        var displays: [MenuBarDisplay] = [.cpuTemp, .gpuTemp, .bothTemps]
        if fanTabVisible { displays.append(.fanRPM) }
        if coreTabVisible { displays.append(.cores) }
        if !appleSilicon { displays.append(.turbo) }
        displays.append(.iconOnly)
        availableMenuBarDisplays = displays
    }

    func isDisplayAvailable(_ display: MenuBarDisplay) -> Bool {
        availableMenuBarDisplays.contains(display)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func runProcess(path: String, args: [String]) -> (Int32, String) {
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
