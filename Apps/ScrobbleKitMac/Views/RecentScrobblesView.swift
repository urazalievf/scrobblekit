import ScrobbleCore
import SwiftData
import SwiftUI

/// This Mac's scrobbles a day at a time. Swipe or right-click a play to
/// retry or delete it.
struct RecentScrobblesView: View {
    @Environment(MenuBarController.self) private var controller

    var body: some View {
        ScrobbleBrowser {
            EmptyView()
        } actions: { record in
            Button(role: .destructive) {
                controller.delete(record)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            // Only plays a send failed on: one just waiting for its turn, or
            // for a service that isn't connected, has nothing to retry.
            if record.canRetry(for: controller.connectedServices) {
                Button {
                    controller.retry(record)
                } label: {
                    Label("Retry Now", systemImage: "arrow.clockwise")
                }
                .tint(.blue)
            }
        }
        .environment(\.connectedServices, controller.connectedServices)
    }
}
