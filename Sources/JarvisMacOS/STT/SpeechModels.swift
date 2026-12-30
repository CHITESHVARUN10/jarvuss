import Combine
import CryptoKit
import Foundation

enum ShortcutSpeechModel: String, CaseIterable {
    case parakeet
    static let key = "jarvis.shortcutSpeech.engine"

    /// Saved choices of models that were removed fall back to Parakeet.
    static var selected: Self {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .parakeet
    }

    var name: String { "Parakeet v2" }
}

struct SpeechModelError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class SpeechModels: ObservableObject {
    struct Asset: Decodable, Sendable {
        let name: String
        let url: URL
        let sha256: String
        let bytes: Int
    }

    struct Model: Decodable, Sendable {
        let id: String
        let name: String
        let source: String
        let detail: String
        let files: [Asset]
        var bytes: Int { files.reduce(0) { $0 + $1.bytes } }
        var revision: String { String(files[0].sha256.prefix(16)) }
    }

    struct Runtime {
        let executable: URL
        let directory: URL
    }

    static let shared = SpeechModels()
    private let models: [Model]
    private let local = RuntimeConfiguration.dataDirectory.appendingPathComponent("speech-models", isDirectory: true)
    private let bundled = Bundle.main.resourceURL?.appendingPathComponent("speech-models", isDirectory: true)
    private let installedRuntimes = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/JarvisSpeech")
    private let developerRuntimes = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".build/speech-runtime")

    @Published private(set) var status: [String: String] = [:]
    private var received: [String: Int] = [:]
    private var downloads: [String: Task<Void, Never>] = [:]
    private var preparing: Set<String> = []
    /// Models that macOS could not adapt yet. They still work, only slower at first.
    private var unprepared: Set<String> = []

    private init() {
        let assets = Bundle.main.url(forResource: "JarvisMacOS_JarvisMacOS", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? Bundle.module
        if let url = assets.url(forResource: "speech-models", withExtension: "json", subdirectory: "Assets"),
           let data = try? Data(contentsOf: url),
           let catalog = try? JSONDecoder().decode([Model].self, from: data) {
            models = catalog.filter { !$0.files.isEmpty }
        } else {
            models = []
        }
    }

    func runtime(_ id: String) throws -> Runtime {
        guard let model = models.first(where: { $0.id == id }) else {
            throw SpeechModelError(message: "Unknown speech model.")
        }
        guard let executable else {
            throw SpeechModelError(message: "\(model.name) needs the speech runtime included with the packaged app.")
        }
        guard let directory = installedDirectory(for: model) else {
            throw SpeechModelError(message: "Install \(model.name) in Settings → Setup first.")
        }
        return Runtime(executable: executable, directory: directory)
    }

    var values: [[String: Any]] {
        models.map { model in
            let available = executable != nil
            let installed = installedDirectory(for: model) != nil
            let stage = Self.stagingDirectory(for: modelDirectory(model, under: local))
            if !installed && received[model.id] == nil { received[model.id] = Self.savedBytes(model, in: stage) }
            let saved = installed ? model.bytes : received[model.id] ?? 0
            return ["bytes": model.bytes, "received": saved, "id": model.id, "name": model.name, "detail": model.detail, "source": model.source,
                    "available": available, "installed": installed && available, "failed": unprepared.contains(model.id), "busy": downloads[model.id] != nil,
                    "status": status[model.id] ?? (available ? (installed ? "Installed" : "") : "Runtime unavailable")]
        }
    }

    /// macOS adapts a model to the Neural Engine the first time, which can take a minute.
    /// Doing it now keeps the first recording fast. Repeated after an update of Jarvis or macOS.
    func prepare(_ id: String) {
        guard !preparing.contains(id), let runtime = try? runtime(id) else { return }
        let built = (try? FileManager.default.attributesOfItem(atPath: runtime.executable.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "jarvis.speech.prepared.\(id)", stamp = "\(runtime.directory.path) \(Int(built)) \(ProcessInfo.processInfo.operatingSystemVersionString)"
        guard UserDefaults.standard.string(forKey: key) != stamp else { return }
        preparing.insert(id)
        unprepared.remove(id)
        status[id] = "Preparing for this Mac…"
        let process = Process()
        process.executableURL = runtime.executable
        process.arguments = [id, runtime.directory.path, "prepare"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let ready = process.terminationStatus == 0
            Task { @MainActor in
                self?.preparing.remove(id)
                if ready { self?.unprepared.remove(id) } else { self?.unprepared.insert(id) }
                self?.status[id] = ready ? "Installed" : "Couldn’t prepare this model. The first recording may be slow."
                if ready { UserDefaults.standard.set(stamp, forKey: key) }
            }
        }
        do { try process.run() } catch { preparing.remove(id); status[id] = error.localizedDescription }
    }

    func install(_ id: String, select: Bool = false) throws {
        guard let model = models.first(where: { $0.id == id }), executable != nil else {
            throw SpeechModelError(message: "This speech runtime is unavailable.")
        }
        guard downloads[id] == nil else { return }
        let destination = modelDirectory(model, under: local)
        status[id] = "Starting download…"
        downloads[id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await Self.install(model, at: destination) { count in
                    Task { @MainActor in
                        guard self.downloads[id] != nil else { return }
                        self.received[id] = count
                        self.status[id] = count == model.bytes ? "Checking files…" : "\(100 * count / model.bytes)%"
                    }
                }
                if select { UserDefaults.standard.set(id, forKey: ShortcutSpeechModel.key) }
                status[id] = "Installed"
                prepare(id)
            } catch {
                status[id] = Task.isCancelled ? "Download paused." : error.localizedDescription
            }
            received[id] = nil
            downloads[id] = nil
        }
    }

    func cancel(_ id: String) { downloads[id]?.cancel() }

    private var executable: URL? {
        let roots = Bundle.main.bundleURL.pathExtension == "app" ? [installedRuntimes] : [developerRuntimes]
        return roots.map { $0.appendingPathComponent("JarvisSpeech") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func modelDirectory(_ model: Model, under root: URL) -> URL {
        root.appendingPathComponent(model.id, isDirectory: true).appendingPathComponent(model.revision, isDirectory: true)
    }

    private func installedDirectory(for model: Model) -> URL? {
        [local, bundled].compactMap { $0 }.map { modelDirectory(model, under: $0) }.first { directory in
            model.files.allSatisfy {
                let values = try? directory.appendingPathComponent($0.name).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                return values?.isRegularFile == true && values?.fileSize == $0.bytes
            }
        }
    }

    nonisolated static func stagingDirectory(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".download-" + destination.lastPathComponent)
    }

    private nonisolated static func size(_ url: URL) -> Int {
        // URL caches resource values, including the length before a resumed write.
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    nonisolated static func savedBytes(_ model: Model, in stage: URL) -> Int {
        model.files.reduce(0) { $0 + min($1.bytes, size(stage.appendingPathComponent($1.name))) }
    }

    nonisolated static func install(_ model: Model, at destination: URL,
                                    configuration: URLSessionConfiguration = .ephemeral,
                                    progress: @escaping @Sendable (Int) -> Void) async throws {
        let fm = FileManager.default
        let stage = stagingDirectory(for: destination)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try fm.attributesOfItem(atPath: stage.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw SpeechModelError(message: "The speech download folder cannot be a link.")
        }
        var completed = 0
        for file in model.files {
            try Task.checkCancellation()
            let target = stage.appendingPathComponent(file.name)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let previous = destination.appendingPathComponent(file.name)
            if size(target) >= file.bytes {
                if size(target) == file.bytes, try checksum(target) == file.sha256 {
                    completed += file.bytes
                    continue
                }
                try fm.removeItem(at: target)
            }
            if !fm.fileExists(atPath: target.path), size(previous) == file.bytes, try checksum(previous) == file.sha256 {
                try fm.linkItem(at: previous, to: target)
            } else {
                let base = completed
                let transfer = try SpeechAssetDownload(file, to: target) { written in
                    progress(base + written)
                }
                try await transfer.run(configuration: configuration)
                guard size(target) == file.bytes else {
                    throw SpeechModelError(message: "Download interrupted. Resume to finish this file.")
                }
                guard try checksum(target) == file.sha256 else {
                    try fm.removeItem(at: target)
                    throw SpeechModelError(message: "Couldn’t verify \(file.name). Try again.")
                }
            }
            completed += file.bytes
            progress(completed)
        }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
    }

    private nonisolated static func checksum(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 1_048_576), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
