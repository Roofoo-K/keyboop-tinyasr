import Foundation

/// Ищет голосовые модели, уже лежащие на этом Mac, в папках любых программ.
///
/// Чужие файлы только ЧИТАЕМ: не копируем, не перемещаем, не удаляем.
/// Запускать умеем whisper.cpp (ggml), Parakeet CoreML (FluidAudio) и Parakeet MLX. Остальные
/// форматы показываем в списке с причиной, почему они не подходят.
///
/// Без вызова пользователя смотрим только в известные папки. Весь диск — лишь по кнопке:
/// macOS может спросить разрешение на доступ к папкам и данным других программ.
enum ModelLocator {
    enum Kind: String, Codable {
        case whisper, parakeetCoreML, parakeetMLX
        // найдены, но запустить нечем
        case argmaxParakeet, whisperKit, whisperPython, nemo, gigaam, fasterWhisper, onnx

        var usable: Bool { self == .whisper || self == .parakeetCoreML || self == .parakeetMLX }
    }

    struct Found: Codable, Equatable {
        let kind: Kind
        let path: String
        let size: Int64
        let modified: Double
        /// Имя из `ModelDownloader.catalog`, если файл whisper совпал по SHA-256.
        let catalogName: String?
    }

    private static let key = "externalVoiceModels"

    /// Результат прошлого поиска без пропавших и изменившихся. Дёшево: только stat.
    static var found: [Found] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([Found].self, from: data) else { return [] }
        return list.filter { stat(of: $0.path)?.modified == $0.modified }
    }

    /// Чужая копия модели из каталога whisper, совпавшая по SHA-256.
    static func path(forCatalog name: String) -> String? {
        found.first { $0.catalogName == name }?.path
    }

    static func sourceName(_ path: String) -> String {
        let p = path.lowercased()
        let known = [("macwhisper", "MacWhisper"), ("whispermate", "Whisper Mate"),
                     ("whisper-mate", "Whisper Mate"), ("whisperscript", "WhisperScript"),
                     ("superwhisper", "Superwhisper"), ("whispertranscription", "Whisper Transcription"),
                     ("/.cache/huggingface", "Hugging Face"), ("/.cache/gigaam", "GigaAM"),
                     ("/fluidaudio/", "FluidAudio")]
        if let hit = known.first(where: { p.contains($0.0) }) { return hit.1 }
        let parts = path.split(separator: "/").map(String.init)
        if let i = parts.firstIndex(where: { $0 == "Application Support" || $0 == "Containers" }), i + 1 < parts.count {
            return parts[i + 1]
        }
        return ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
    }

    /// Имя модели для списка: у кэша Hugging Face берём имя репозитория, а не хеш ревизии.
    static func displayName(_ path: String) -> String {
        if let repo = path.split(separator: "/").first(where: { $0.hasPrefix("models--") }) {
            return String(repo.components(separatedBy: "--").last ?? String(repo))
        }
        return (path as NSString).lastPathComponent
    }

    /// Поиск в фоне, `done` — на главном потоке. `deep`: весь домашний каталог и общие папки.
    static func scan(deep: Bool, done: (([Found]) -> Void)? = nil) {
        queue.async {
            let previous = found
            var hits: [String: Kind] = [:]
            for p in previous { hits[p.path] = p.kind }
            for root in roots(deep: deep) { walk(root, maxDepth: deep ? 12 : 7, into: &hits) }

            let own = VoiceController.modelsDir.resolvingSymlinksInPath().path + "/"
            var result: [Found] = []
            for (path, kind) in hits.sorted(by: { $0.key < $1.key }) {
                guard !(path + "/").hasPrefix(own), let s = stat(of: path) else { continue }
                if let old = previous.first(where: { $0.path == path && $0.size == s.size && $0.modified == s.modified }) {
                    result.append(old)          // уже проверяли — второй раз 1.6 ГБ не хешируем
                    continue
                }
                var catalogName: String?
                if kind == .whisper {
                    let sha = ModelDownloader.sha256(ofFileAt: URL(fileURLWithPath: path))
                    catalogName = ModelDownloader.catalog.first { $0.sha256 == sha }?.name
                }
                result.append(Found(kind: kind, path: path, size: s.size, modified: s.modified, catalogName: catalogName))
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(result), forKey: key)
            kbLog("модели других программ: найдено \(result.count), из них можно запустить \(result.filter { $0.kind.usable }.count)")
            DispatchQueue.main.async { done?(result) }
        }
    }

    private static let queue = DispatchQueue(label: "keyboop.model-locator", qos: .utility)

    private static func roots(deep: Bool) -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if deep {
            return [home, URL(fileURLWithPath: "/Users/Shared"), URL(fileURLWithPath: "/Library/Application Support")]
        }
        return ["Library/Application Support/MacWhisper/models",
                "Library/Application Support/superwhisper",
                "Library/Application Support/WhisperScript",
                "Library/Application Support/Whisper Mate",
                "Library/Application Support/FluidAudio/Models",
                ".cache/huggingface/hub", ".cache/gigaam"].map { home.appendingPathComponent($0) }
    }

    /// Медиатеки, почта и облачные диски: моделей там нет, а обход долгий и может качать файлы из облака.
    private static let skipped: Set<String> = [".Trash", ".git", "node_modules", "Pictures", "Music", "Movies",
                                               "Mail", "Messages", "Mobile Documents", "CloudStorage", "Photos"]

    private static func walk(_ root: URL, maxDepth: Int, into hits: inout [String: Kind]) {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) else { return }
        for case let url as URL in walker {
            let name = url.lastPathComponent
            if skipped.contains(name) || walker.level > maxDepth { walker.skipDescendants(); continue }
            if name.hasSuffix(".mlmodelc") { walker.skipDescendants() }
            if let hit = classify(url, name) { hits[hit.path] = hit.kind }
        }
    }

    private static func classify(_ url: URL, _ name: String) -> (path: String, kind: Kind)? {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        func sibling(_ n: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(n).path) }
        let lower = url.path.lowercased()
        func mentions(_ words: [String]) -> Bool { words.contains { lower.contains($0) } }
        var size: Int64 { stat(of: url.path)?.size ?? 0 }

        switch name {
        case "Encoder.mlmodelc" where sibling("parakeet_vocab.json"):
            return (dir.path, .parakeetCoreML)
        case "AudioEncoder.mlmodelc" where sibling("TextDecoder.mlmodelc"):
            return (dir.path, mentions(["parakeet"]) ? .argmaxParakeet : .whisperKit)
        case "config.json" where sibling("model.safetensors"):
            guard size < 5_000_000, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            if text.contains("nemo.collections.asr") && mentions(["parakeet"]) { return (dir.path, .parakeetMLX) }
            if text.contains("\"model_type\": \"whisper\"") || text.contains("\"n_audio_state\"") { return (dir.path, .whisperPython) }
            return nil
        case "model.bin" where sibling("vocabulary.txt") || sibling("vocabulary.json"):
            return mentions(["whisper"]) ? (dir.path, .fasterWhisper) : nil
        default:
            break
        }
        switch url.pathExtension {
        case "bin":
            return size > 10_000_000 && isWhisperModel(url.path) ? (url.resolvingSymlinksInPath().path, .whisper) : nil
        case "nemo":
            return (url.path, .nemo)
        case "ckpt":
            return mentions(["gigaam"]) ? (url.path, .gigaam) : nil
        case "onnx":
            return mentions(["whisper", "parakeet", "sensevoice", "gigaam"]) && !mentions(["silero", "vad"])
                && size > 10_000_000 ? (dir.path, .onnx) : nil
        default:
            return nil
        }
    }

    /// Размер (для папки — сумма файлов, символические ссылки кэша Hugging Face разворачиваем).
    private static func stat(of path: String) -> (size: Int64, modified: Double)? {
        let fm = FileManager.default
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let a = try? fm.attributesOfItem(atPath: real),
              let date = a[.modificationDate] as? Date else { return nil }
        var size = (a[.size] as? NSNumber)?.int64Value ?? 0
        if a[.type] as? FileAttributeType == .typeDirectory {
            size = 0
            for sub in (try? fm.subpathsOfDirectory(atPath: real)) ?? [] {
                let file = URL(fileURLWithPath: real).appendingPathComponent(sub).resolvingSymlinksInPath().path
                if let fa = try? fm.attributesOfItem(atPath: file), fa[.type] as? FileAttributeType == .typeRegular {
                    size += (fa[.size] as? NSNumber)?.int64Value ?? 0
                }
            }
        }
        return (size, date.timeIntervalSince1970)
    }

    /// Заголовок ggml: магия 0x67676d6c и n_vocab. У whisper словарь 51864–51866 токенов;
    /// так отсеиваются VAD-модели и модели llama, лежащие в тех же `.bin`.
    static func isWhisperModel(_ path: String) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 8), head.count == 8 else { return false }
        let b = [UInt8](head)
        func u32(_ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[i + $1]) << (8 * $1) } }
        return u32(0) == 0x6767_6d6c && (51864...51866).contains(u32(4))
    }
}
