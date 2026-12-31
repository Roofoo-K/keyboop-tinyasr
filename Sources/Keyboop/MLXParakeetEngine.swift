import Foundation

/// Parakeet в формате MLX (скачанный, например, `parakeet-mlx`). Свою MLX-библиотеку в приложение не
/// кладём: запускаем установленный у пользователя `parakeet-mlx` как долгоживущий помощник.
/// Сеть помощнику запрещена (HF_HUB_OFFLINE), модель грузится из найденной папки.
/// Протокол: на вход UInt32 число отсчётов + Float32 16 кГц, на выход строка JSON.
final class MLXParakeetEngine {
    static let shared = MLXParakeetEngine()

    /// Python из окружения uv или pipx, где установлен parakeet-mlx.
    static var runtime: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [".local/share/uv/tools/parakeet-mlx/bin/python", ".local/pipx/venvs/parakeet-mlx/bin/python"]
            .map { home + "/" + $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private let queue = DispatchQueue(label: "keyboop.mlx-parakeet", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var modelPath = ""
    private(set) var loaded = false

    private static let script = """
    import sys, os, json, struct
    out = os.fdopen(os.dup(1), "w")
    os.dup2(2, 1)
    import numpy as np, mlx.core as mx
    from parakeet_mlx import from_pretrained
    from parakeet_mlx.audio import get_logmel
    model = from_pretrained(sys.argv[1])
    print(json.dumps({"ready": True}), file=out, flush=True)
    while True:
        head = sys.stdin.buffer.read(4)
        if len(head) < 4: break
        n = struct.unpack("<I", head)[0]
        audio = np.frombuffer(sys.stdin.buffer.read(n * 4), dtype=np.float32).copy()
        try:
            text = model.generate(get_logmel(mx.array(audio), model.preprocessor_config))[0].text
            reply = {"text": text.strip()}
        except Exception as e:
            reply = {"error": str(e)}
        print(json.dumps(reply), file=out, flush=True)
    """

    private func readReply() -> [String: Any]? {
        guard let output else { return nil }
        var line = Data()
        while let byte = try? output.read(upToCount: 1), !byte.isEmpty {
            if byte.first == 10 { return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] }
            line.append(byte)
        }
        return nil          // помощник умер
    }

    private func load(_ path: String) -> Bool {
        if loaded, modelPath == path, process?.isRunning == true { return true }
        stop()
        guard let python = Self.runtime, FileManager.default.fileExists(atPath: path) else { return false }
        signal(SIGPIPE, SIG_IGN)     // запись в умершего помощника не должна ронять приложение
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", "-c", Self.script, path]
        p.environment = ProcessInfo.processInfo.environment.merging(["HF_HUB_OFFLINE": "1"]) { _, new in new }
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            kbLog("parakeet-mlx: не запустился: \(error.localizedDescription)")
            return false
        }
        process = p; input = stdin.fileHandleForWriting; output = stdout.fileHandleForReading
        guard readReply()?["ready"] as? Bool == true else {
            kbLog("parakeet-mlx: модель не загрузилась")
            stop()
            return false
        }
        modelPath = path; loaded = true
        return true
    }

    private func stop() {
        try? input?.close()
        process?.terminate()
        process = nil; input = nil; output = nil; loaded = false
    }

    func preload(_ path: String) { queue.async { _ = self.load(path) } }
    func unload() { queue.async { self.stop() } }

    /// PCM 16 кГц mono. nil — помощник не смог.
    func transcribe(samples: [Float], modelPath path: String) async -> String? {
        await withCheckedContinuation { c in
            queue.async {
                guard !samples.isEmpty, self.load(path), let input = self.input else { return c.resume(returning: nil) }
                var count = UInt32(samples.count).littleEndian
                var data = Data(bytes: &count, count: 4)
                samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
                do { try input.write(contentsOf: data) } catch {
                    self.stop()
                    return c.resume(returning: nil)
                }
                guard let reply = self.readReply() else { self.stop(); return c.resume(returning: nil) }
                c.resume(returning: reply["text"] as? String)
            }
        }
    }
}
