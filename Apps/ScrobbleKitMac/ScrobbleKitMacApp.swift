import AppKit
import ScrobbleCore
import SwiftUI

@main
struct ScrobbleKitMacApp: App {
    @State private var controller = MenuBarController.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environment(controller)
                .modelContainer(controller.container)
        } label: {
            Image(systemName: controller.menuBarSymbol)
                .accessibilityLabel(Text("ScrobbleKit: \(controller.summary.headline)"))
                #if DEBUG
                .modifier(PreviewOpener())
                #endif
        }
        .menuBarExtraStyle(.window)

        Settings {
            PreferencesView()
                .environment(controller)
                .modelContainer(controller.container)
        }
    }
}
