import Foundation

/// Live-listening voice gate that measures the room instead of assuming it.
///
/// The old gate used fixed levels (start above -42 dB, stop below -50 dB).
/// A normal room with a fan or laptop hum idles around -41 dB, so silence
/// opened a recording the moment the mic came on and the recording never
/// closed: the level never dropped to -50 dB, no transcript was produced,
/// and "Jarvis, …" did nothing. This gate tracks the background noise floor
/// and sets both thresholds relative to it, keeping the old fixed values as
/// the minimums for quiet rooms.
struct AdaptiveVoiceGate {
    /// Speech must rise this far above the background to start a recording.
    static let startMarginDB: Float = 4
    /// Speech ends once the level falls back within this margin of the floor.
    static let continueMarginDB: Float = 2
    /// Quiet-room thresholds: never trigger below these levels.
    static let minimumStartDB: Float = -42
    static let minimumContinueDB: Float = -50

    /// Falling toward a quieter level is fast: dips between words reveal the floor.
    private static let fallRate: Float = 0.1
    /// Rising is slow so a talker does not lift the floor to their own level.
    private static let riseDBPerSecond: Float = 0.5
    private static let riseDBPerSecondDuringVoice: Float = 0.1

    /// The first half second after the mic opens only measures the room.
    static let calibrationSeconds: TimeInterval = 0.5

    private(set) var noiseFloorDB: Float = -160
    private(set) var isSeeded = false
    private var calibrationRemaining: TimeInterval = calibrationSeconds

    var isCalibrating: Bool { !isSeeded || calibrationRemaining > 0 }

    var startThresholdDB: Float { max(Self.minimumStartDB, noiseFloorDB + Self.startMarginDB) }
    var continueThresholdDB: Float { max(Self.minimumContinueDB, noiseFloorDB + Self.continueMarginDB) }

    mutating func reset() {
        noiseFloorDB = -160
        isSeeded = false
        calibrationRemaining = Self.calibrationSeconds
    }

    /// Feeds one smoothed level. `inVoice` slows the floor's rise while a
    /// recording is open; `elapsed` is the time since the previous level.
    mutating func observe(_ level: Float, inVoice: Bool, elapsed: TimeInterval) {
        // Digital silence while the input device starts is not the room.
        guard level.isFinite, level > -120 else { return }
        guard isSeeded else {
            noiseFloorDB = level
            isSeeded = true
            return
        }
        if calibrationRemaining > 0 {
            calibrationRemaining -= max(elapsed, 0)
            // Average the opening levels instead of trusting the first buffer.
            noiseFloorDB += (level - noiseFloorDB) * 0.3
            return
        }
        if level < noiseFloorDB {
            noiseFloorDB += (level - noiseFloorDB) * Self.fallRate
        } else {
            let seconds = Float(min(max(elapsed, 0), 0.5))
            let rate = inVoice ? Self.riseDBPerSecondDuringVoice : Self.riseDBPerSecond
            noiseFloorDB = min(level, noiseFloorDB + rate * seconds)
        }
    }

    /// Voice decision for the current level, with hysteresis.
    func isVoice(_ level: Float, wasVoice: Bool) -> Bool {
        guard !isCalibrating else { return false }
        return level > (wasVoice ? continueThresholdDB : startThresholdDB)
    }
}
