import Combine
import CryptoKit
import Foundation

enum ShortcutSpeechModel: String, CaseIterable {
    case moonshine, fluid

    /// Whisper Turbo and SpeedASR were removed; old saved choices fall back to Fluid Speech Pro.
    static var selected: Self {
        UserDefaults.standard.string(forKey: "jarvis.shortcutSpeech.engine").flatMap(Self.init(rawValue:)) ?? .fluid
    }
}

enum LiveSpeechModel: String {
    case apple, moonshine

    static var selected: Self {
        let value = ProcessInfo.processInfo.environment["JARVIS_LIVE_SPEECH"]
            ?? UserDefaults.standard.string(forKey: "jarvis.liveSpeech.engine")
        return value.flatMap(Self.init(rawValue:)) ?? .apple
    }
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
        var revision: String { String(files[0].sha256.prefix(16)) }
        var executable: String { id == "moonshine" ? "JarvisMoonshine" : "JarvisOfflineSpeech" }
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
    private var downloads: [String: Task<Void, Never>] = [:]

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
        guard let executable = executable(for: model) else {
            throw SpeechModelError(message: "\(model.name) needs the speech runtime included with the packaged app.")
        }
        guard let directory = installedDirectory(for: model) else {
            throw SpeechModelError(message: "Install \(model.name) in Settings → Setup first.")
        }
        return Runtime(executable: executable, directory: directory)
    }

    var values: [[String: Any]] {
        models.map { model in
            let available = executable(for: model) != nil
            let installed = installedDirectory(for: model) != nil
            return ["id": model.id, "name": model.name, "detail": model.detail, "source": model.source,
                    "available": available, "installed": installed && available, "busy": downloads[model.id] != nil,
                    "status": status[model.id] ?? (available ? (installed ? "Installed" : "") : "Runtime unavailable")]
        }
    }

    func install(_ id: String) throws {
        guard let model = models.first(where: { $0.id == id }), executable(for: model) != nil else {
            throw SpeechModelError(message: "This speech runtime is unavailable.")
        }
        guard downloads[id] == nil else { return }
        let destination = modelDirectory(model, under: local)
        status[id] = "Starting download…"
        downloads[id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await Self.install(model, at: destination) { label in
                    await MainActor.run { self.status[id] = label }
                }
                status[id] = "Installed"
            } catch {
                status[id] = Task.isCancelled ? "Download cancelled." : error.localizedDescription
            }
            downloads[id] = nil
        }
    }

    func cancel(_ id: String) { downloads[id]?.cancel() }

    private func executable(for model: Model) -> URL? {
        let roots = Bundle.main.bundleURL.pathExtension == "app" ? [installedRuntimes] : [developerRuntimes]
        return roots.map { $0.appendingPathComponent(model.executable) }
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

    private nonisolated static func install(_ model: Model, at destination: URL,
                                            progress: @escaping @Sendable (String) async -> Void) async throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = parent.appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        for (index, file) in model.files.enumerated() {
            try Task.checkCancellation()
            let target = stage.appendingPathComponent(file.name)
            let previous = destination.appendingPathComponent(file.name)
            if fm.fileExists(atPath: previous.path), try checksum(previous) == file.sha256 {
                try fm.linkItem(at: previous, to: target)
                continue
            }
            await progress("Downloading file \(index + 1) of \(model.files.count)…")
            let (url, response) = try await session.download(from: file.url)
            defer { try? fm.removeItem(at: url) }
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
                throw SpeechModelError(message: "Download failed for \(file.name). Try again.")
            }
            guard try checksum(url) == file.sha256 else {
                throw SpeechModelError(message: "Integrity check failed for \(file.name). Try again.")
            }
            try fm.moveItem(at: url, to: target)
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
