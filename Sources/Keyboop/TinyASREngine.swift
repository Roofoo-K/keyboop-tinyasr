import Foundation

/// TinyASR (Telegram): маленький локальный движок распознавания на процессоре, пакет en/ru/uk.
/// Рантайм — https://github.com/dkaraush/tinyasr (Apache-2.0), статическая библиотека с C API.
/// Только arm64; на Intel `supported == false`.
final class TinyASREngine {
    static let shared = TinyASREngine()

    #if arch(arm64)
    static let supported = true
    #else
    static let supported = false
    #endif

    /// Неизменяемая ревизия Hugging Face и хеши скачиваемых (сжатых) файлов.
    private static let revision = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
    private static let files: [(name: String, sha256: String)] = [
        ("en-ru-uk.tzf", "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
        ("silero_vad.onnx", "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"),
        ("tinylid.bin", "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876"),
    ]

    static var directory: URL { VoiceController.modelsDir.appendingPathComponent("tinyasr", isDirectory: true) }
    private static func file(_ i: Int) -> String { directory.appendingPathComponent(files[i].name).path }

    static var modelInstalled: Bool {
        supported && files.indices.allSatisfy { FileManager.default.fileExists(atPath: file($0)) }
    }

    private let queue = DispatchQueue(label: "keyboop.tinyasr", qos: .userInitiated)

    // MARK: - Скачивание (только по действию пользователя)

    func download(progress: @escaping (Double) -> Void) async -> Bool {
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            for (i, f) in Self.files.enumerated() {
                let url = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(Self.revision)/models/\(f.name).gz")!
                let (tmp, response) = try await URLSession.shared.download(from: url)
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      ModelDownloader.sha256(ofFileAt: tmp) == f.sha256 else {
                    kbLog("tinyasr: \(f.name) не скачался или хеш не сошёлся")
                    return false
                }
                try Self.gunzip(tmp, to: URL(fileURLWithPath: Self.file(i)))
                progress(Double(i + 1) / Double(Self.files.count))
            }
            return true
        } catch {
            kbLog("tinyasr: не скачалось: \(error.localizedDescription)")
            return false
        }
    }

    /// Распаковываем во временный файл и переименовываем: обрыв не оставит половину модели.
    private static func gunzip(_ source: URL, to dest: URL) throws {
        let part = dest.appendingPathExtension("part")
        FileManager.default.createFile(atPath: part.path, contents: nil)
        let out = try FileHandle(forWritingTo: part)
        defer { try? out.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        p.arguments = ["-c"]
        p.standardInput = try FileHandle(forReadingFrom: source)
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
    }

    func delete(completion: @escaping (Bool) -> Void) {
        queue.async {
            self.release()
            let ok = (try? FileManager.default.removeItem(at: Self.directory)) != nil
            DispatchQueue.main.async { completion(ok) }
        }
    }

    // MARK: - Модель

    #if arch(arm64)
    private var models: OpaquePointer?
    private var lid: OpaquePointer?

    private func load() -> Bool {
        if models != nil { return true }
        guard Self.modelInstalled else { return false }
        var err = [CChar](repeating: 0, count: 256)
        models = tinyasr_load_file(Self.file(0), Self.file(1), &err, err.count)
        guard let models else {
            kbLog("tinyasr: модель не загрузилась: \(String(cString: err))")
            return false
        }
        tinyasr_set_threads(models, UInt32(min(4, WhisperBridge.transcribeThreads)))
        if let data = FileManager.default.contents(atPath: Self.file(2)),
           let vad = FileManager.default.contents(atPath: Self.file(1)) {
            data.withUnsafeBytes { lid = tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
            if let lid { vad.withUnsafeBytes { _ = tinylid_set_vad(lid, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) } }
        }
        return true
    }

    private func release() {
        if let models { tinyasr_free(models) }
        if let lid { tinylid_free(lid) }
        models = nil; lid = nil
    }

    private func language(_ setting: String, _ samples: [Float]) -> String {
        if ["ru", "en", "uk"].contains(setting) { return setting }
        var out = [CChar](repeating: 0, count: 32)
        if let lid, tinylid_detect(lid, samples, samples.count, "ru,en,uk", &out, out.count, nil) == 1 {
            return String(cString: out)
        }
        return "ru"
    }

    private func run(_ samples: [Float], _ setting: String) -> String? {
        guard load(), let models, !samples.isEmpty else { return nil }
        let lang = language(setting, samples)
        var err = [CChar](repeating: 0, count: 256)
        guard let f = tinyasr_file_new(models, lang, 0, &err, err.count) else {
            kbLog("tinyasr: \(String(cString: err))")
            return nil
        }
        defer { tinyasr_file_free(f) }
        var words: [String] = []
        func drain() {
            while let c = tinyasr_file_next(f) {
                let json = Data(String(cString: c).utf8)
                let items = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] ?? []
                words += items.compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespaces) }
            }
        }
        // Без паузы в начале движок теряет первое слово (замер: «Привет,» пропадал, с 0.5 с — на месте).
        let silence = [Float](repeating: 0, count: 8_000)
        (silence + samples + silence).withUnsafeBufferPointer { tinyasr_file_push(f, $0.baseAddress, $0.count) }
        drain()
        tinyasr_file_finish(f)
        drain()
        return words.filter { !$0.isEmpty }.joined(separator: " ")
    }
    #else
    private func load() -> Bool { false }
    private func release() {}
    private func run(_ samples: [Float], _ setting: String) -> String? { nil }
    #endif

    func preload() { queue.async { _ = self.load() } }
    func unload() { queue.async { self.release() } }

    /// PCM 16 кГц mono. nil — движок не смог; "" — в записи нет слов.
    func transcribe(samples: [Float], language: String) async -> String? {
        await withCheckedContinuation { c in
            queue.async { c.resume(returning: self.run(samples, language)) }
        }
    }
}
