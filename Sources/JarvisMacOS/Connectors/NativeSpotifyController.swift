import AppKit
import Foundation

/// Player writes go to Spotify's local scripting interface, never its Web API.
struct NativeSpotifyController {
    typealias Runner = ([String]) async throws -> ProcessOutput
    var resolve: (String, String, Bool) async throws -> NativeSpotifyLookup.NativeTarget = {
        try await NativeSpotifyLookup.nativeTarget(kind: $0, name: $1, shuffle: $2)
    }
    var run: Runner = { arguments in
        let worker = Task.detached(priority: .userInitiated) {
            try await sendPlayerEvents(arguments)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }
    var prepare: () async throws -> Void = {
        try await launchSpotify()
    }

    func execute(_ action: MediaAction) async -> ControllerResult {
        do {
            try Task.checkCancellation()
            var uri = "", expectedTrack = "", shuffle = "keep", command = "play"
            switch action {
            case .play: break
            case .pause: command = "pause"
            case .nextTrack: command = "next"
            case .previousTrack: command = "previous"
            case .setShuffle(let enabled): command = "shuffle"; shuffle = String(enabled)
            case .playSong(let name):
                let target = try await resolve("song", name, false)
                uri = target.uri; expectedTrack = target.trackURI ?? target.uri; command = "target"
            case .playPlaylist(let name), .playPlaylistWithShuffle(let name, _):
                if case .playPlaylistWithShuffle(_, let enabled) = action { shuffle = String(enabled) }
                let target = try await resolve("playlist", name, shuffle == "true")
                uri = target.uri; expectedTrack = target.trackURI ?? ""; command = "target"
            case .playLikedSongs, .playLikedWithShuffle:
                if case .playLikedWithShuffle(let enabled) = action { shuffle = String(enabled) }
                let target = try await resolve("liked", "", shuffle == "true")
                uri = target.uri; expectedTrack = target.trackURI ?? ""; command = "liked"
            }
            // The URI is passed in an Apple event text descriptor.
            if command == "target" {
                guard uri.hasPrefix("spotify:"), !uri.contains("\n"), !uri.contains("\t") else {
                    return ControllerResult(message: "Spotify returned an invalid music identifier.", success: false)
                }
            }
            try Task.checkCancellation()
            if command == "play" || command == "target" || command == "liked" { try await prepare() }
            try Task.checkCancellation()
            let output = try await run([command, uri, expectedTrack, shuffle])
            guard output.status == 0, output.stdout == "confirmed" else {
                let detail = output.stderr
                if detail.contains("-1743") {
                    return ControllerResult(message: "Allow Jarvis to control Spotify in System Settings → Privacy & Security → Automation, then try again.", success: false)
                }
                return ControllerResult(message: detail.isEmpty ? "Spotify did not confirm the requested action. Open Spotify and try again." : "Spotify: \(detail)", success: false)
            }
            let verification: EffectVerification
            switch action {
            case .playPlaylist, .playPlaylistWithShuffle: verification = .unavailable
            default: verification = .verified
            }
            // Spotify exposes playback state but no playlist-context readback.
            let message = verification == .unavailable
                ? "Spotify playback started for \(action.description). Playlist identity could not be read back."
                : "Spotify: \(action.description) confirmed on this Mac."
            return ControllerResult(message: message, success: true, verification: verification)
        } catch is CancellationError {
            return ControllerResult(message: "Spotify command cancelled.", success: false)
        } catch {
            return ControllerResult(message: error.localizedDescription, success: false)
        }
    }

    @MainActor private static func launchSpotify() async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") else {
            throw NativeSpotifyError.unavailable("Install Spotify on this Mac to control playback.")
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }

    private static func sendPlayerEvents(_ arguments: [String]) async throws -> ProcessOutput {
        let operation = arguments[0], uri = arguments[1], expectedTrack = arguments[2], shuffle = arguments[3]
        guard let spotify = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first else {
            throw NativeSpotifyError.unavailable("Open Spotify before controlling playback.")
        }
        typealias AE = NativeAppleEvents
        let target = AE.Descriptor(processIdentifier: spotify.processIdentifier)
        let trackID = AE.property("ID  ", of: AE.property("pTrk"))
        func read(_ property: AE.Descriptor) throws -> AE.Descriptor? {
            try AE.send(AE.event("core", "getd", target: target, direct: property), timeout: 1)
        }
        func currentTrack() throws -> String {
            do { return try read(trackID)?.stringValue ?? "" }
            catch let error as NSError where [-1728, -1700].contains(error.code) { return "" }
        }
        func play(_ command: StaticString) throws {
            _ = try AE.send(AE.event("spfy", command, target: target), timeout: 2)
        }
        do {
            try Task.checkCancellation()
            let oldTrack = operation == "next" || operation == "previous" ? try currentTrack() : ""
            switch operation {
            case "play": try play("Play")
            case "pause": try play("Paus")
            case "next": try play("Next")
            case "previous": try play("Prev")
            case "target":
                let track = expectedTrack.isEmpty ? uri : expectedTrack
                let event = AE.event("spfy", "PCtx", target: target, direct: AE.Descriptor(string: track))
                if track != uri { event.setParam(AE.Descriptor(string: uri), forKeyword: AE.code("cotx")) }
                _ = try AE.send(event, timeout: 2)
            case "shuffle", "liked": break
            default: throw NativeSpotifyError.unavailable("Unknown Spotify command.")
            }

            let deadline = ContinuousClock.now + .seconds(4)
            var ready = false
            var delay = Duration.milliseconds(10)
            repeat {
                try Task.checkCancellation()
                switch operation {
                case "shuffle": ready = true
                case "pause":
                    let state = try read(AE.property("pPlS"))?.enumCodeValue
                    ready = state == AE.code("kPSp") || state == AE.code("kPSS")
                case "next": let track = try currentTrack(); ready = !track.isEmpty && track != oldTrack
                case "previous":
                    let track = try currentTrack()
                    ready = !track.isEmpty && track != oldTrack
                    if !ready, !track.isEmpty,
                       let position = try read(AE.property("pPos"))?.coerce(toDescriptorType: AE.code("doub")) {
                        ready = position.doubleValue < 3
                    }
                default:
                    let isPlaying = try read(AE.property("pPlS"))?.enumCodeValue == AE.code("kPSP")
                    let track = isPlaying ? try currentTrack() : ""
                    ready = !track.isEmpty && (expectedTrack.isEmpty || expectedTrack == track)
                }
                if !ready { try await waitForConfirmation(until: deadline, delay: &delay) }
            } while !ready && ContinuousClock.now < deadline
            guard ready else {
                throw NativeSpotifyError.unavailable("Spotify did not confirm the requested playback state. Open Spotify and try again.")
            }
            if ["play", "target", "liked"].contains(operation), try read(AE.property("pVol"))?.int32Value == 0 {
                throw NativeSpotifyError.unavailable("Spotify volume is zero. Raise its volume and try again.")
            }

            if shuffle != "keep" {
                guard try read(AE.property("pReE"))?.booleanValue == true else {
                    throw NativeSpotifyError.unavailable("Shuffle is unavailable in this Spotify context.")
                }
                let property = AE.property("pShu")
                let enabled = shuffle == "true"
                let event = AE.event("core", "setd", target: target, direct: property)
                event.setParam(AE.Descriptor(boolean: enabled), forKeyword: AE.code("data"))
                _ = try AE.send(event, timeout: 2)
                let deadline = ContinuousClock.now + .seconds(3)
                var delay = Duration.milliseconds(10)
                while try read(property)?.booleanValue != enabled {
                    guard ContinuousClock.now < deadline else {
                        throw NativeSpotifyError.unavailable(operation == "target"
                            ? "Playback started, but Spotify did not confirm shuffle." : "Spotify did not confirm shuffle.")
                    }
                    try await waitForConfirmation(until: deadline, delay: &delay)
                }
            }
            return ProcessOutput(status: 0, stdout: "confirmed", stderr: "")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let failure = error as NSError
            return ProcessOutput(status: -1, stdout: "", stderr: "\(failure.localizedDescription) (\(failure.code))")
        }
    }

    private static func waitForConfirmation(until deadline: ContinuousClock.Instant, delay: inout Duration) async throws {
        let now = ContinuousClock.now
        guard now < deadline else { return }
        try await Task.sleep(until: min(deadline, now + delay), clock: .continuous)
        delay = min(.milliseconds(80), delay * 2)
    }

}
