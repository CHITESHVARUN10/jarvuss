import SwiftUI

struct ContentView: View {
    let appState: AppState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        DesktopInterface(appState: appState)
            .background {
                if !reduceTransparency {
                    NativeGlassMaterial(behindWindow: true)
                        .clipShape(.rect(cornerRadius: 26))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                Color.clear
                    .frame(width: 174, height: 22)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .accessibilityHidden(true)
            }
            .ignoresSafeArea()
            .frame(minWidth: 420, minHeight: 500)
            .preferredColorScheme(.dark)
    }
}
