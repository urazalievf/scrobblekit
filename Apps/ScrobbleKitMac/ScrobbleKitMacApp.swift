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
                #if DEBUG
                .modifier(PreviewWindowKeeper())
                #endif
        }
    }

    /// Two copies running (a TestFlight build and a development build, say)
    /// would both capture and send every play. A second copy brings the
    /// first one forward and quits before it opens the database or watches
    /// Music. Two launched together each see the other: only the newer one
    /// quits. Preview runs (`-ScrobbleKitPreview YES`), which do neither, are
    /// left alone. Sample plays alone are the full app, with the real store,
    /// Keychain and Music: that copy quits like any other.
    private static func leaveToRunningCopy() {
        #if DEBUG
        if PreviewMode.isOn { return }
        #endif
        let me = NSRunningApplication.current
        guard let id = Bundle.main.bundleIdentifier,
              let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                  .first(where: { $0.processIdentifier != me.processIdentifier && !$0.isTerminated && isOlder($0, than: me) })
        else { return }
        Log.capture.info("ScrobbleKit is already running (pid \(running.processIdentifier, privacy: .public)); quitting this copy")
        _ = running.activate(options: [])
        exit(0)
    }

    /// The earlier launch; launched at the same moment, or with a launch time
    /// missing, the lower process ID. Both copies reach the same answer.
    private static func isOlder(_ app: NSRunningApplication, than other: NSRunningApplication) -> Bool {
        if let launched = app.launchDate, let otherLaunched = other.launchDate, launched != otherLaunched {
            return launched < otherLaunched
        }
        return app.processIdentifier < other.processIdentifier
    }
}
