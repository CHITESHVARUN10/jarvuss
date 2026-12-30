import Foundation

enum HelperSetup {
    static func prepare(onLine: @escaping (String) -> Void) async -> String {
        guard BackendServiceManager.mode != .off else {
            return "Turn the backend to Automatic or Always running in Assistant before preparing it."
        }
        onLine("Starting the local helper…")
        let ready = await BackendServiceManager.ensureRunningForFeature()
        onLine(ready ? "The helper is ready." : "Preparation failed. See Jarvis/logs/backend.log in Application Support.")
        return ready ? "Local helper is ready." : "Could not prepare the helper. Check the backend logs and retry."
    }
}
