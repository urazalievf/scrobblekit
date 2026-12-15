import AppKit
import ScrobbleCore
import SwiftUI

@main
struct ScrobbleKitMacApp: App {
    @State private var controller: MenuBarController

    init() {
        Self.leaveToRunningCopy()
        _controller = State(initialValue: MenuBarController.shared)
    }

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

    /// Two copies running (a TestFlight build and a development build, say)
    /// would both capture and send every play. A second copy brings the
    /// first one forward and quits before it opens the database or watches
    /// Music. Preview runs, which do neither, are left alone.
    private static func leaveToRunningCopy() {
        #if DEBUG
        if PreviewMode.isOn { return }
        #endif
        let me = ProcessInfo.processInfo.processIdentifier
        guard let id = Bundle.main.bundleIdentifier,
              let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                  .first(where: { $0.processIdentifier != me && !$0.isTerminated })
        else { return }
        Log.capture.info("ScrobbleKit is already running (pid \(running.processIdentifier, privacy: .public)); quitting this copy")
        _ = running.activate(options: [])
        exit(0)
    }
}
