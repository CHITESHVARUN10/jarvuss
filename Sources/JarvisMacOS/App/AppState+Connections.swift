import AppKit
import Foundation

extension AppState {
    func refreshSpotifyStatus() async {
        spotifyNativeAvailable = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") != nil
        spotifyLinked = spotifyNativeAvailable
        spotifyStatusText = spotifyNativeAvailable ? "Native Spotify available" : "Install Spotify"
    }

    /// Probe GET /api/tags (2 s timeout) — drives the Ollama chip.
    func refreshOllamaStatus() async {
        guard let url = URL(string: "http://127.0.0.1:11434/api/tags") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            ollamaReachable = ((response as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let models = payload?["models"] as? [[String: Any]] ?? []
            ollamaModelInstalled = ollamaReachable && models.contains { $0["name"] as? String == JarvisModel.name }
        } catch {
            ollamaReachable = false
            ollamaModelInstalled = false
        }
        ollamaStatusText = !ollamaReachable ? "Offline — commands still work"
            : ollamaModelInstalled ? "qwen2.5 · 1.5b instruct" : "Model missing — pull it in Setup"
    }

}
