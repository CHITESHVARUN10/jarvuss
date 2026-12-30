import Foundation
import XCTest
@testable import JarvisMacOS

final class SetupGuideTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private let suite = "jarvis.guide.tests." + UUID().uuidString

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: folder)
    }

    private func launch() -> SetupGuide {
        SetupGuide.prepareFirstLaunch(defaults: defaults, previousSessions: folder.appendingPathComponent("sessions"))
        return SetupGuide(defaults: defaults)
    }

    func testFirstLaunchResumesAfterQuitAndHonorsSkipUntilReopened() throws {
        var guide = launch()
        XCTAssertTrue(guide.isOpen)
        XCTAssertEqual(guide.step, .welcome)
        guide.move("next", microphone: false, model: false)
        guide.save(to: defaults)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sessions"), withIntermediateDirectories: false)
        guide = launch()
        XCTAssertTrue(guide.isOpen)
        XCTAssertEqual(guide.step, .microphone)
        guide.move("skip", microphone: false, model: false)
        guide.save(to: defaults)
        guide = launch()
        XCTAssertFalse(guide.isOpen)
        guide.move("open", microphone: false, model: false)
        XCTAssertTrue(guide.isOpen)
        XCTAssertEqual(guide.step, .microphone)
    }

    func testRecognizesLegacyUsersWithoutDependingOnCurrentPermissions() throws {
        defaults.set(true, forKey: "jarvis.setup.completed")
        XCTAssertFalse(launch().isOpen)
        defaults.removePersistentDomain(forName: suite)
        // A model that has since been removed still marks an existing user.
        defaults.set("removed-model", forKey: "jarvis.shortcutSpeech.engine")
        XCTAssertFalse(launch().isOpen)
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sessions"), withIntermediateDirectories: false)
        XCTAssertFalse(launch().isOpen)
    }

    func testOnlyMicrophoneAndSelectedModelGateVoice() {
        var guide = SetupGuide(step: .microphone)
        guide.move("next", microphone: false, model: true)
        XCTAssertEqual(guide.step, .microphone)
        guide.move("next", microphone: true, model: false)
        XCTAssertEqual(guide.step, .access)
        guide.move("next", microphone: true, model: false)
        XCTAssertEqual(guide.step, .model)
        guide.move("next", microphone: true, model: false)
        XCTAssertEqual(guide.step, .model)
        for step in [SetupGuide.Step.assistant, .practice, .done] {
            guide.move("next", microphone: true, model: true)
            XCTAssertEqual(guide.step, step)
        }
        guide.move("next", microphone: true, model: true)
        XCTAssertFalse(guide.isOpen)
        guide.save(to: defaults)
        XCTAssertFalse(launch().isOpen)
        guide.move("open", microphone: true, model: true)
        XCTAssertEqual(guide.step, .welcome)
    }

    func testMissingRequirementsAfterResumingReturnToRightStep() {
        var guide = SetupGuide(step: .practice)
        guide.move("next", microphone: true, model: false)
        XCTAssertEqual(guide.step, .model)
        guide.move("next", microphone: false, model: false)
        XCTAssertEqual(guide.step, .microphone)
        guide.move("back", microphone: false, model: false)
        guide.move("back", microphone: false, model: false)
        XCTAssertEqual(guide.step, .welcome)
    }

    private func model(_ scenario: String) -> SpeechModels.Model {
        .init(id: "sample", name: "Sample", source: "Test", detail: "Three bytes", files: [
            .init(name: "file", url: URL(string: "https://example.invalid/" + scenario)!,
                  sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", bytes: 3)
        ])
    }

    func testResumeAndServersThatIgnoreRange() async throws {
        for scenario in ["range", "full"] {
            let destination = folder.appendingPathComponent(scenario)
            let stage = SpeechModels.stagingDirectory(for: destination)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            try Data("a".utf8).write(to: stage.appendingPathComponent("file"))
            XCTAssertEqual(SpeechModels.savedBytes(model(scenario), in: stage), 1)
            try await SpeechModels.install(model(scenario), at: destination, configuration: ModelResponse.configuration) { _ in }
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file")), Data("abc".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        }
    }

    func testResumeCannotOverwriteAnotherFileThroughALink() async throws {
        for kind in ["hard", "symbolic"] {
            let destination = folder.appendingPathComponent(kind)
            let stage = SpeechModels.stagingDirectory(for: destination)
            let fm = FileManager.default
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            let original = stage.appendingPathComponent("a")
            let target = stage.appendingPathComponent("file")
            try Data("a".utf8).write(to: original)
            if kind == "hard" {
                try fm.linkItem(at: original, to: target)
            } else {
                try fm.createSymbolicLink(atPath: target.path, withDestinationPath: "a")
            }
            do {
                try await SpeechModels.install(model("full"), at: destination, configuration: ModelResponse.configuration) { _ in }
                XCTFail("Accepted a linked download target")
            } catch {
                XCTAssertEqual(try Data(contentsOf: original), Data("a".utf8))
            }
        }
    }

    func testLinkedStagingFolderCannotRedirectAResume() async throws {
        let destination = folder.appendingPathComponent("download")
        let other = folder.appendingPathComponent("unrelated")
        let original = other.appendingPathComponent("file")
        let fm = FileManager.default
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: original)
        try fm.createSymbolicLink(at: SpeechModels.stagingDirectory(for: destination), withDestinationURL: other)
        do {
            try await SpeechModels.install(model("full"), at: destination, configuration: ModelResponse.configuration) { _ in }
            XCTFail("Accepted a linked staging directory")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: original), Data("a".utf8))
    }

    func testPauseClosesFileBeforeResuming() async throws {
        let destination = folder.appendingPathComponent("paused")
        let stage = SpeechModels.stagingDirectory(for: destination)
        let sample = model("pause")
        let task = Task {
            try await SpeechModels.install(sample, at: destination, configuration: ModelResponse.configuration) { _ in }
        }
        for _ in 0..<100 {
            if SpeechModels.savedBytes(sample, in: stage) == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("A paused transfer must not install")
        } catch {
            XCTAssertEqual(SpeechModels.savedBytes(sample, in: stage), 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
        try await SpeechModels.install(model("range"), at: destination, configuration: ModelResponse.configuration) { _ in }
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file")), Data("abc".utf8))
    }

    func testInterruptedDownloadKeepsBytesButCorruptFileIsDiscarded() async throws {
        let destination = folder.appendingPathComponent("test")
        let stage = SpeechModels.stagingDirectory(for: destination)
        for scenario in ["interrupted", "corrupt"] {
            do {
                try await SpeechModels.install(model(scenario), at: destination, configuration: ModelResponse.configuration) { _ in }
                XCTFail("A broken download must not install")
            } catch {
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                XCTAssertEqual(SpeechModels.savedBytes(model(scenario), in: stage), scenario == "interrupted" ? 1 : 0)
            }
        }
    }
}

private final class ModelResponse: URLProtocol {
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelResponse.self]
        return configuration
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!, scenario = url.lastPathComponent
        if scenario != "interrupted" && scenario != "pause" { XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=1-") }
        let partial = scenario == "range"
        let response = HTTPURLResponse(url: url, statusCode: partial ? 206 : 200, httpVersion: nil,
                                       headerFields: partial ? ["Content-Range": "bytes 1-2/3"] : ["Content-Type": "application/octet-stream", "Content-Length": "3"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = ["pause": "a", "range": "bc", "full": "abc", "interrupted": "a", "corrupt": "xyz"][scenario]!
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        if scenario == "pause" { return }
        // A short successful HTTP body still represents an interrupted file.
        client?.urlProtocolDidFinishLoading(self)
    }
}
