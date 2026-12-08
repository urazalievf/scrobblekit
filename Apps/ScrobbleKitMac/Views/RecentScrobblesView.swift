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
            if !record.isFullySent {
                Button {
                    controller.retry(record)
                } label: {
                    Label("Retry Now", systemImage: "arrow.clockwise")
                }
                .tint(.blue)
            }
        }
    }
}
