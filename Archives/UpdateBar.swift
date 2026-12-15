import SparkleUI
import SwiftUI

/// The bottom of the main window, where SparkleUI's pill shows the step of an update, such as
/// "Update Available: 0.2.0", while one goes on. A click on the pill opens the release notes and
/// the update's buttons in a popover.
///
/// The bar takes its room below the content, which the window grows by, and then fades in. It
/// fades out before it gives its room back. Without its room, it hangs below the window, where
/// it doesn't show, but the pill stays in the window: SparkleUI shows the details the user asks
/// for, with Check for Updates…, in the pill's popover while a pill is in a window, and in a
/// window of their own while none is.
struct UpdateBar: View {
    /// Its height, which the main window grows by for it.
    static let height: CGFloat = 40
    /// How long, in seconds, the window takes to grow for it or shrink back, and it takes to fade
    /// in or out.
    static let duration: TimeInterval = 0.3

    let updates: Updates
    /// Whether it takes its room below the content.
    var hasRoom = false
    /// Whether it shows, once it has its room.
    var isVisible = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            UpdatePill(updates: updates)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(isVisible)
        .accessibilityHidden(!isVisible)
        .frame(height: hasRoom ? Self.height : 0, alignment: .top)
    }
}
