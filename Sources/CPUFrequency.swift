import Foundation
import Combine

/// Актуальная частота процессора (средняя по активным логическим потокам).
/// Данные берутся из IOReport (счётчики MSR ACNT/MCNT) без прав root.
@MainActor
final class CPUFrequencyMonitor: ObservableObject {
    static let shared = CPUFrequencyMonitor()

    @Published private(set) var currentMHz: Double?
    @Published private(set) var minMHz: Double?
    @Published private(set) var maxMHz: Double?

    private var ctx: OpaquePointer?
    private var timer: Timer?
    private var smoothed: Double?
    private var lastPublished: Double?
    private var started = false

    private init() {}

    deinit {
        timer?.invalidate()
        if let ctx {
            cpufreq_destroy(ctx)
        }
    }

    func start() {
        guard !started else { return }
        started = true
        if ctx == nil {
            ctx = cpufreq_create()
        }
        guard ctx != nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sample()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func sample() {
        guard let ctx else { return }
        var avg = 0.0
        var lo = 0.0
        var hi = 0.0
        var active: Int32 = 0
        guard cpufreq_sample(ctx, &avg, &lo, &hi, &active) != 0, avg > 0 else { return }
        let value = smoothed.map { $0 + (avg - $0) * 0.35 } ?? avg
        smoothed = value
        if minMHz != lo { minMHz = lo }
        if maxMHz != hi { maxMHz = hi }
        if lastPublished == nil || abs((lastPublished ?? 0) - value) >= 5.0 {
            lastPublished = value
            currentMHz = value
        }
    }

    var ghzText: String? {
        guard let mhz = currentMHz, mhz > 0 else { return nil }
        return String(format: "%.2f %@", mhz / 1000.0, L("ГГц", "GHz"))
    }

    var headerText: String? {
        guard let text = ghzText else { return nil }
        return L("Частота: ", "Frequency: ") + text
    }

    var shortText: String? {
        guard let mhz = currentMHz, mhz > 0 else { return nil }
        return String(format: "%.2f %@", mhz / 1000.0, L("ГГц", "GHz"))
    }
}
