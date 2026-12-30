import AppKit

@MainActor
class AgentProgram: AgentSession {
    typealias JSON = [String: Any]
    let kind: AgentKind
    private let executable: URL?
    private let stream = AsyncStream.makeStream(of: AgentEvent.self)
    var events: AsyncStream<AgentEvent> { stream.stream }
    private var termination: NSObjectProtocol?
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var closed = false, ready = false, retried = false
    private(set) var child: AgentProcess?
    private(set) var model: String?, effort: String?
    /// The program takes its model and reasoning only when it starts.
    var restartsForModel: Bool { false }
    var choices = [AgentModel]()
    private var turn: UUID?
    private(set) var active = false

    init(_ kind: AgentKind, executable: URL?) {
        self.kind = kind
        self.executable = executable ?? kind.executable
        termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } }
    }

    deinit {
        if let termination { NotificationCenter.default.removeObserver(termination) }
        stream.continuation.finish()
    }

    func launch(_ process: AgentProcess) throws { throw CocoaError(.featureUnsupported) }
    func receive(_ message: JSON) { malformed() }
    func prompt(_ text: String, image: Data?) { fail() }
    func interrupt() {}

    func warm() async {
        guard !closed, !ready else { return }
        await withCheckedContinuation { waiting in
            waiters.append(waiting)
            if child == nil { open() }
        }
    }

    private func open() {
        guard let executable else { fail(.failed("Install \(kind.name) to use live control.")); return }
        do {
            let process = try AgentProcess(executable)
            child = process
            process.message = { [weak self, weak process] value in
                guard let self, let process, child === process else { return }
                receive(value)
            }
            process.lost = { [weak self, weak process] broken in
                guard let self, let process, child === process else { return }
                if broken { malformed(); return }
                let restart = !retried && !active
                disconnect()
                if restart { retried = true; open() }
                else { fail(.failed("\(kind.name) disconnected.")) }
            }
            try launch(process)
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self, weak process] in
                guard let self, let process, child === process, !ready else { return }
                fail(.failed("\(kind.name) didn’t respond in time."))
            }
        } catch { unsafe() }
    }

    func connected() {
        ready = true
        resume()
    }

    private func resume() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func setModel(_ model: String?, effort: String?) {
        guard model != self.model || effort != self.effort else { return }
        self.model = model
        self.effort = effort
        guard restartsForModel, turn == nil, child != nil else { return }
        disconnect()
        resume()
    }
    func models() async -> [AgentModel] { await warm(); return choices }

    func startTurn(text: String, image: Data?) async {
        guard !closed, turn == nil else { return }
        let current = UUID()
        turn = current
        await warm()
        guard turn == current else { return }
        guard ready, !Task.isCancelled else { cancel(); return }
        retried = false
        active = true
        prompt(text, image: image)
    }

    func delta(_ text: String) { if active { stream.continuation.yield(.textDelta(text)) } }

    func cancel() {
        guard turn != nil else { return }
        if active { interrupt() }
        // Neither protocol tags every text chunk with a turn ID.
        disconnect(graceful: active)
        finish()
        resume()
    }

    func malformed() { fail(.failed("\(kind.name) returned an unreadable response.")) }
    func unsafe() { fail(.failed("Jarvis couldn’t isolate \(kind.name).")) }

    func signIn() {
        let command = kind == .claude ? "claude auth login" : kind == .antigravity ? "agy login" : "opencode auth login"
        fail(.needsSignIn("Run \(command) to sign in."))
    }

    func rejected(_ error: Any) {
        let reason = String(describing: error).lowercased()
        if ["-32000", "unauthorized", "authentication", "sign in", "login", "not logged", "401", "invalid_api_key", "auth_required"]
            .contains(where: reason.contains) { signIn() }
        else if ["rate_limit", "rate limit", "usage limit", "usage_limit", "limit reached", "quota", "resource_exhausted", "429"]
            .contains(where: reason.contains) { fail(.failed("\(kind.name) has reached its usage limit.")) }
        else { fail() }
    }

    func fail(_ event: AgentEvent? = nil) {
        disconnect()
        finish(event ?? .failed("\(kind.name) couldn’t complete that request."))
        resume()
    }

    func finish(_ event: AgentEvent = .turnFinished) {
        turn = nil
        active = false
        stream.continuation.yield(event)
    }

    private func disconnect(graceful: Bool = false) {
        child?.close(graceful: graceful)
        child = nil
        ready = false
        choices = []
    }

    func shutdown() {
        disconnect()
        if turn != nil { finish() }
        closed = true
        resume()
        stream.continuation.finish()
    }
}

@MainActor
final class AgentProcess {
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    var cwd: URL { root.appendingPathComponent("work") }
    let program: URL
    var message: ((AgentProgram.JSON) -> Void)?
    var lost: ((Bool) -> Void)?
    private let process = Process()
    private let input = Pipe()
    private let writer = DispatchQueue(label: "Jarvis.agent.stdin")
    private var closed = false

    init(_ program: URL) throws {
        guard let path = realpath(program.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(path) }
        self.program = URL(fileURLWithPath: String(cString: path))
        for folder in [root, cwd] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }

    func run(_ args: [String], environment: [String: String] = [:], profile: String? = nil) throws {
        var env = ["HOME": NSHomeDirectory(), "USER": NSUserName(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": root.path]
        env.merge(environment) { _, new in new }
        process.environment = env
        process.currentDirectoryURL = cwd
        if let profile {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-D", "PROGRAM=\(program.path)", "-D", "ROOT=\(root.path)", "-D", "HOME=\(NSHomeDirectory())",
                                 "-p", profile, program.path] + args
        } else {
            process.executableURL = program
            process.arguments = args
        }
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.lost?(false) }
        }
        try process.run()
        read(output.fileHandleForReading)
    }

    private func read(_ handle: FileHandle) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var data = Data(), broken = false
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
                while let end = data.firstIndex(of: 10) {
                    let line = data[..<end]
                    data.removeSubrange(...end)
                    if line.isEmpty { continue }
                    guard line.count <= 4_194_304, let value = try? JSONSerialization.jsonObject(with: line) as? AgentProgram.JSON
                    else { broken = true; break }
                    DispatchQueue.main.async { [weak self] in
                        if self?.closed == false { self?.message?(value) }
                    }
                }
                if broken || data.count > 4_194_304 { break }
            }
            let malformed = broken || !data.isEmpty
            DispatchQueue.main.async { [weak self] in self?.lost?(malformed) }
        }
    }

    func send(_ value: AgentProgram.JSON) {
        guard !closed, var data = try? JSONSerialization.data(withJSONObject: value) else { return }
        data.append(10)
        let output = input.fileHandleForWriting
        writer.async { [weak self, data] in
            do { try output.write(contentsOf: data) }
            catch { DispatchQueue.main.async { [weak self] in self?.lost?(false) } }
        }
    }

    nonisolated private static func children(_ pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        var ids = [pid_t](repeating: 0, count: 128)
        let count = proc_listchildpids(pid, &ids, Int32(ids.count * MemoryLayout<pid_t>.stride))
        return ids.prefix(max(0, Int(count))).filter { $0 > 0 }.flatMap { [$0] + children($0) }
    }

    nonisolated private static func terminate(_ process: Process, _ root: URL) {
        let pid = process.processIdentifier
        if pid > 0, pid != getpgrp() {
            let descendants = process.isRunning ? children(pid) : []
            kill(-pid, SIGKILL)
            if process.isRunning { kill(pid, SIGKILL) }
            for child in descendants { kill(child, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func close(graceful: Bool = false) {
        guard !closed else { return }
        closed = true
        lost = nil
        if graceful {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [process, root] in Self.terminate(process, root) }
        } else { Self.terminate(process, root) }
    }

    deinit {
        guard !closed else { return }
        Self.terminate(process, root)
    }
}
