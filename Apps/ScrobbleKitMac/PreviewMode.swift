#if DEBUG
import AppKit
import ScrobbleCore
import SwiftUI

/// Debug builds only. `-ScrobbleKitPreview YES` runs the app on an in-memory
/// database and Keychain, without watching Music or sending anything, and
/// opens Preferences. For screenshots:
///
///     -preferencesTab accounts -preferencesAccount lastfm   which pane to show
///     -ScrobbleKitPreviewListenBrainz <user>   ListenBrainz connected (made up, see `PreviewKeychain`)
///     -ScrobbleKitPreviewLastFM <user>         Last.fm with the user's own key, logged in
///     -ScrobbleKitPreviewLastFMKey YES         Last.fm with the user's own key, not logged in
///     -ScrobbleKitSamplePlays YES              four weeks of made-up plays (Scrobbles, Charts)
///                                              and a made-up track playing
///     -ScrobbleKitPreviewMenu YES              show the menu bar window's view, in a panel of its
///                                              own, instead of Preferences
///     -ScrobbleKitPreviewDark YES              in dark mode, whatever the Mac is set to
///     -ScrobbleKitSnapshot <name>              save the window it opened as <name>.png in the
///                                              app's temporary folder (it's sandboxed), then quit
///
/// A preview never makes itself the active app. Started with `open -g`, its
/// window opens behind the windows of every other app (see `keepBehind`).
/// Picture Preferences with `screencapture -l<window id>` then: the snapshot
/// shows the selected row of an inactive window as a black box.
enum PreviewMode {
    static let isOn = UserDefaults.standard.bool(forKey: "ScrobbleKitPreview")
    static let opensMenu = UserDefaults.standard.bool(forKey: "ScrobbleKitPreviewMenu")
    static let isDark = UserDefaults.standard.bool(forKey: "ScrobbleKitPreviewDark")

    /// Settings the app and its queue, Recently Played poller and capture
    /// check keep (such as a refused key or "Catch plays from my other
    /// devices"), apart from the real app's and emptied at each launch.
    /// Call it once: each call empties it again.
    static func defaults() -> UserDefaults {
        let name = "ScrobbleKitPreview"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// An in-memory Keychain, seeded from the launch arguments.
    static func keychain() -> KeychainStore {
        PreviewKeychain.fromLaunchArguments()
    }

    /// The menu bar window's view in a panel of its own, the same width and
    /// rounded like it: a `MenuBarExtra` window opens only on a click on the
    /// menu bar icon, which an app can't make. The panel keeps it on screen.
    @MainActor private static var menuPanel: NSPanel?

    @MainActor
    static func showMenu() {
        let controller = MenuBarController.shared
        let hosting = NSHostingView(rootView: MenuView()
            .environment(controller)
            .modelContainer(controller.container))
        let size = hosting.fittingSize
        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        background.material = .popover
        background.blendingMode = .withinWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        hosting.frame = background.bounds
        hosting.autoresizingMask = [.width, .height]
        background.addSubview(hosting)
        let panel = NSPanel(contentRect: background.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = background
        // A panel hides while its app is inactive, which a preview started
        // with `open -g` always is.
        panel.hidesOnDeactivate = false
        keepBehind(panel)
        panel.center()
        panel.orderFront(nil)
        menuPanel = panel
    }

    /// While the app is inactive, keeps a preview's window behind the windows
    /// of the app in use. Its order alone isn't enough: macOS 27 puts an
    /// inactive app's new panel on top even for `orderFront(nil)`. A window one
    /// level below normal stays behind normal windows, however it's ordered.
    @MainActor
    static func keepBehind(_ window: NSWindow) {
        guard !NSApp.isActive else { return }
        window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
    }

    /// Saves the window it opened once it has had time to draw.
    @MainActor
    static func scheduleSnapshot() {
        guard let name = UserDefaults.standard.string(forKey: "ScrobbleKitSnapshot") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".png")
            // The menu's panel has no title bar to keep; Preferences's does.
            let view = opensMenu
                ? menuPanel?.contentView
                : NSApp.windows.first { $0.isVisible && $0.frame.width > 500 }.flatMap { $0.contentView?.superview ?? $0.contentView }
            if let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                print("Snapshot: \(url.path)")
            } else {
                print("Snapshot: no window to save among \(NSApp.windows.map { "\($0.className) \($0.frame)" })")
            }
            NSApp.terminate(nil)
        }
    }
}

/// Opens Preferences, or the menu bar window, at launch. It sits on the menu
/// bar icon, the only view SwiftUI draws at launch, because `openSettings` is
/// the only way into Preferences.
struct PreviewOpener: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.task {
            guard PreviewMode.isOn else { return }
            if PreviewMode.isDark { NSApp.appearance = NSAppearance(named: .darkAqua) }
            if PreviewMode.opensMenu {
                PreviewMode.showMenu()
            } else {
                openSettings()
            }
            PreviewMode.scheduleSnapshot()
        }
    }
}

/// Keeps the Preferences window of a preview behind other apps' windows.
/// SwiftUI makes that window, so this sets it up from a view inside it, as the
/// view moves into the window and before the window shows.
struct PreviewWindowKeeper: ViewModifier {
    func body(content: Content) -> some View {
        content.background {
            if PreviewMode.isOn { Keeper() }
        }
    }

    private struct Keeper: NSViewRepresentable {
        func makeNSView(context: Context) -> NSView { KeeperView() }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private final class KeeperView: NSView {
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let newWindow { PreviewMode.keepBehind(newWindow) }
        }
    }
}
#endif
