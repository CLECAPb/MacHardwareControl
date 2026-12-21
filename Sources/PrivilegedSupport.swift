import Foundation
import CoreGraphics
import Darwin

/// Запуск встроенных утилит с тайм-аутом: после выхода Mac из сна дочерний
/// процесс не должен навсегда блокировать обновление интерфейса.
enum ToolRunner {
    nonisolated static func run(path: String, args: [String], timeout: TimeInterval = 8) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return (-1, "")
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 1.0) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1.0)
            }
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let status: Int32 = process.isRunning ? -1 : process.terminationStatus
        return (status, String(data: data, encoding: .utf8) ?? "")
    }
}

/// Размеры окна: у каждого раздела своя высота, чтобы не оставалось пустых полей.
enum AppLayout {
    static let windowWidth: CGFloat = 560

    /// Высота сводной плитки на вкладке «Процессор».
    static let summaryTileHeight: CGFloat = 98

    /// Высота секции Turbo Boost вкладки «Процессор».
    static let turboSectionHeight: CGFloat = 112

    /// Высота содержимого вкладки «Ядра»: базовые 2 ряда плиток (до 8 ядер),
    /// каждый дополнительный/недостающий ряд меняет высоту на 72 pt.
    static func coreContentHeight(maxCores: Int) -> CGFloat {
        let cores = max(maxCores, 1)
        let rows = (cores + 3) / 4
        return 395 + summaryTileHeight + turboSectionHeight + CGFloat(rows - 2) * 72
    }

    /// Вкладка «Графика» (2 видеокарты, 2 ряда показателей, режим графики).
    static let gpuContentHeight: CGFloat = 597

    /// Вкладка «Вентиляторы» (температуры, 2 вентилятора, кривая, кнопки).
    static let fanContentHeight: CGFloat = 632

    /// Заглушка, когда на Mac нет доступных функций управления.
    static let emptyContentHeight: CGFloat = 300
}

/// Общие функции для запуска встроенных helper-утилит (corectl, gpuctl, fanctl)
/// с правами администратора через Authorization Services.
enum PrivilegedRunner {
    struct Result {
        let rc: Int32
        let output: String?
        let error: String?
    }

    /// Копирует helper во временный каталог пользователя: root-процесс,
    /// запущенный через Authorization Services, не всегда имеет доступ к TCC-защищённым
    /// папкам (Рабочий стол, Документы, Загрузки), где может лежать приложение.
    /// Обычный FileManager.copyItem использует clonefileat и в ad-hoc приложении
    /// с Рабочего стола может зависнуть, поэтому копируем байты вручную.
    nonisolated static func stageHelper(named name: String, from sourcePath: String) throws -> String {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yadra-\(getuid())", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let dst = dir.appendingPathComponent(name)
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
        try data.write(to: dst, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.path)
        return dst.path
    }

    /// Копирует каталог (например, .kext) во временный каталог пользователя.
    nonisolated static func stageDirectory(named name: String, from sourcePath: String) throws -> String {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yadra-\(getuid())", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let dst = dir.appendingPathComponent(name)
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        try copyTree(from: URL(fileURLWithPath: sourcePath), to: dst)
        return dst.path
    }

    nonisolated private static func copyTree(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else {
            throw PrivilegedSessionError(message: L("Не найден компонент ", "Missing component ") + src.lastPathComponent)
        }
        if isDir.boolValue {
            try fm.createDirectory(at: dst, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            let children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)
            for child in children {
                try copyTree(from: child, to: dst.appendingPathComponent(child.lastPathComponent))
            }
        } else {
            let data = try Data(contentsOf: src)
            try data.write(to: dst, options: [.atomic])
            let attrs = try? fm.attributesOfItem(atPath: src.path)
            let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: dst.path)
        }
    }

    /// Запускает toolPath от root через системный диалог пароля администратора.
    nonisolated static func run(toolPath: String, args: [String], prompt: String) -> Result {
        let mutableArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        defer {
            for pointer in mutableArgs {
                free(pointer)
            }
        }
        var pointers: [UnsafePointer<CChar>?] = mutableArgs.map { UnsafePointer($0) }
        pointers.append(nil)

        var outPtr: UnsafeMutablePointer<CChar>?
        var errPtr: UnsafeMutablePointer<CChar>?

        let rc: Int32 = pointers.withUnsafeBufferPointer { buffer in
            ct_run_privileged(toolPath, buffer.baseAddress, Int32(args.count), prompt, &outPtr, &errPtr)
        }

        var output: String?
        var error: String?
        if let outPtr {
            output = String(cString: outPtr)
            ct_free(outPtr)
        }
        if let errPtr {
            error = String(cString: errPtr)
            ct_free(errPtr)
        }
        return Result(rc: rc, output: output, error: error)
    }

    nonisolated static func isCanceled(_ error: String?) -> Bool {
        guard let error else { return false }
        return error.contains("отменена") || error.localizedCaseInsensitiveContains("cancel")
    }
}

struct PrivilegedSessionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Долгоживущая root-сессия с помощником (например, `fanctl serve`).
/// Канал — stdin/stdout запущенного процесса; при закрытии канала помощник
/// получает EOF и восстанавливает безопасное состояние.
final class PrivilegedSession {
    private var handle: UnsafeMutableRawPointer?
    private let lock = NSLock()

    init(toolPath: String, args: [String], prompt: String) throws {
        let mutableArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        defer {
            for pointer in mutableArgs {
                free(pointer)
            }
        }
        var pointers: [UnsafePointer<CChar>?] = mutableArgs.map { UnsafePointer($0) }
        pointers.append(nil)

        var outHandle: UnsafeMutableRawPointer?
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc: Int32 = pointers.withUnsafeBufferPointer { buffer in
            ct_session_open(toolPath, buffer.baseAddress, Int32(args.count), prompt, &outHandle, &errPtr)
        }
        var errorMessage: String?
        if let errPtr {
            errorMessage = String(cString: errPtr)
            ct_free(errPtr)
        }
        guard rc == 0, let handle = outHandle else {
            throw PrivilegedSessionError(message: errorMessage
                ?? L("Не удалось запустить помощник (код \(rc)).", "Couldn’t launch the helper (code \(rc))."))
        }
        self.handle = handle
    }

    func send(_ line: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { return false }
        let data = line + "\n"
        return data.withCString { pointer in
            ct_session_send(handle, pointer, strlen(pointer)) == 0
        }
    }

    /// Запускает фоновое чтение строк; onLine/onEnd вызываются в главном потоке.
    func startReading(onLine: @escaping (String) -> Void, onEnd: @escaping () -> Void) {
        lock.lock()
        let handle = self.handle
        lock.unlock()
        guard let handle else {
            DispatchQueue.main.async { onEnd() }
            return
        }

        let queue = DispatchQueue(label: "local.yadra.privileged-session.read", qos: .utility)
        queue.async {
            var pending = Data()
            var buffer = [CChar](repeating: 0, count: 1024)
            while true {
                let count = buffer.withUnsafeMutableBufferPointer { pointer in
                    ct_session_read(handle, pointer.baseAddress, pointer.count - 1)
                }
                if count <= 0 { break }
                pending.append(contentsOf: buffer[0..<Int(count)].map { UInt8(bitPattern: $0) })
                while let newline = pending.firstIndex(of: 0x0A) {
                    let lineData = pending.subdata(in: pending.startIndex..<newline)
                    pending.removeSubrange(pending.startIndex...newline)
                    if let line = String(data: lineData, encoding: .utf8) {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        DispatchQueue.main.async { onLine(trimmed) }
                    }
                }
            }
            DispatchQueue.main.async { onEnd() }
        }
    }

    /// Закрывает канал: помощник получает EOF и восстанавливает авторежим.
    /// Память не освобождается (безопасно вызывать при завершении приложения).
    func shutdown() {
        lock.lock()
        if let handle {
            ct_session_shutdown(handle)
        }
        lock.unlock()
    }

    /// Вызывать только после завершения читающего потока (onEnd).
    func freeAfterReaderEnded() {
        lock.lock()
        if let handle {
            ct_session_free(handle)
            self.handle = nil
        }
        lock.unlock()
    }
}
