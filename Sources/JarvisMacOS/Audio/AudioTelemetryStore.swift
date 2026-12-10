import Combine

/// High-frequency microphone updates observed only by the meters.
@MainActor
final class AudioTelemetryStore: ObservableObject {
    @Published var decibels: Float = -160
    @Published var normalized: Double = 0
}
