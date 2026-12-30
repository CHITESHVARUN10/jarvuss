import AppKit
import Foundation

extension AppState {
    func refreshSpotifyStatus() async {
        spotifyNativeAvailable = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") != nil
        spotifyLinked = spotifyNativeAvailable
        spotifyStatusText = spotifyNativeAvailable ? "Native Spotify available" : "Install Spotify"
    }
}
