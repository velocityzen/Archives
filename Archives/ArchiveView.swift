import SparkleUI
import SwiftUI

struct ArchiveView: View {
    /// The most rows of the queue that show at once: more scroll.
    static let maxVisibleRows = 20
    /// The least height of the header above the queue's list, which shows what's extracting,
    /// that all is done, or, once all is done and some failed, what the empty window says: it
    /// grows to fit what it shows.
    static let minimumHeaderHeight: CGFloat = 50
    /// The height of the window's title bar, which the view reaches under.
    static let titleBarHeight: CGFloat = 32
    /// The height of the app icon's box above "Drop archives to extract" in the empty window.
    static let glyphHeight: CGFloat = 64
    /// The height of the app icon's box beside "Drop archives to extract" above the list: a row's
    /// icon's.
    static let rowGlyphHeight: CGFloat = 16

    var state: ArchivesState
    var updates: Updates
    /// Told the height the queue takes below the title bar, as it changes: the window takes it.
    var onQueueHeight: (CGFloat) -> Void = { _ in }
    /// Told the height of the update bar, or none, as the window grows for it or shrinks back:
    /// it returns once the window has.
    var onUpdateBar: (CGFloat) async -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var isTargeted = false
    @State private var picker = ArchivePicker()
    /// The height of the header above the list, measured.
    @State private var headerHeight = ArchiveView.minimumHeaderHeight
    /// The height of a row of the list with its divider, measured: they're all as high.
    @State private var rowHeight: CGFloat = 0
    /// Whether the update bar takes its room below the content, which the window grows by.
    @State private var hasUpdateBarRoom = false
    /// Whether the update bar shows, once it has its room.
    @State private var isUpdateBarVisible = false
    /// The content's height, measured: the window's, without the update bar's.
    @State private var contentHeight: CGFloat = 0
    /// The content's height, held while the window grows for the update bar or shrinks back:
    /// the content stays where it is, at the window's top, while the window's bottom moves.
    @State private var heldHeight: CGFloat?
    /// The row measured for `rowHeight`, which never shows.
    private static let sampleItem = ArchiveItem(url: URL(fileURLWithPath: "/archive.zip"), status: .pending)

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if state.items.isEmpty {
                    idleView
                } else {
                    // Below the title bar; alone, as far above the bottom, in the middle of the
                    // window, as the empty window's words are.
                    queueView
                        .safeAreaPadding(state.hasMultiple ? .top : .vertical, Self.titleBarHeight)
                        .onChange(of: queueHeight, initial: true) { _, height in
                            onQueueHeight(height)
                        }
                }
            }
            .frame(
                minWidth: MainWindow.minimumSize.width, minHeight: MainWindow.minimumSize.height,
                idealHeight: idealHeight
            )
            .frame(height: heldHeight)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                contentHeight = height
            }

            UpdateBar(updates: updates, hasRoom: hasUpdateBarRoom, isVisible: isUpdateBarVisible)
        }
        // The content at the top while the window is taller, as it grows or shrinks.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: updates.state != .idle) {
            await showUpdateBar(updates.state != .idle)
        }
        .background {
            VisualEffectView(
                material: .menu,
                blendingMode: .behindWindow
            )
            .overlay(isTargeted ? Color.accentColor.opacity(0.1) : Color.clear)
            .animation(.easeInOut(duration: 0.2), value: isTargeted)
        }
        .ignoresSafeArea(.all)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar(removing: .title)
        .dropDestination(for: URL.self) { urls, _ in
            let supportedUrls = urls.filter { ArchiveRegistry.isSupported(url: $0) }
            guard !supportedUrls.isEmpty else { return false }
            state.enqueue(supportedUrls, from: .window)
            return true
        } isTargeted: { targeted in
            isTargeted = targeted
        }
    }

    private var idleView: some View {
        VStack(spacing: 16) {
            // The app icon's box, drawn in the window's color: VoiceOver reads the words below.
            Image(.appGlyph)
                .resizable()
                .scaledToFit()
                .frame(height: Self.glyphHeight)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
                .scaleEffect(isTargeted ? 1.15 : 1.0)
                .animation(.easeInOut(duration: 0.2), value: isTargeted)
            Text("Drop archives to extract")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
        // A click anywhere in it, or a double click, opens a panel to choose archives in.
        .contentShape(Rectangle())
        .onTapGesture(perform: chooseArchives)
        // The click that brings the window forward opens it too, when Archives isn't in front.
        .allowsWindowActivationEvents()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, chooseArchives)
    }

    /// Above the list, once every archive is done and some failed, which stay for their errors
    /// to be read: what the empty window says, in a row, as a row's icon and name are. A click
    /// opens the panel to choose archives in, as in the empty window.
    private var dropMoreView: some View {
        HStack(spacing: 12) {
            Image(.appGlyph)
                .resizable()
                .scaledToFit()
                .frame(height: Self.rowGlyphHeight)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Drop archives to extract")
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: chooseArchives)
        .allowsWindowActivationEvents()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, chooseArchives)
    }

    /// Grows the window for the update bar, and then fades the bar in, as an update starts to
    /// show. Fades the bar out, and then shrinks the window back, as none shows. A change while
    /// it does cancels it, and the next goes on from where it is.
    private func showUpdateBar(_ shows: Bool) async {
        if shows {
            if !hasUpdateBarRoom {
                // The window grows below the content, and the bar then takes what it grew by.
                heldHeight = contentHeight
                await onUpdateBar(UpdateBar.height)
                guard !Task.isCancelled else { return }
                hasUpdateBarRoom = true
                heldHeight = nil
            }
            withAnimation(fade) {
                isUpdateBarVisible = true
            }
        } else {
            if isUpdateBarVisible {
                withAnimation(fade) {
                    isUpdateBarVisible = false
                }
                if !reducesMotion {
                    guard (try? await Task.sleep(for: .seconds(UpdateBar.duration))) != nil else { return }
                }
            }
            guard hasUpdateBarRoom || heldHeight != nil else { return }
            // The bar gives its room back below the content, and the window then shrinks.
            heldHeight = contentHeight
            hasUpdateBarRoom = false
            await onUpdateBar(0)
            guard !Task.isCancelled else { return }
            heldHeight = nil
        }
    }

    /// How the update bar fades in or out: at once, for a user who asked for less motion.
    private var fade: Animation? {
        reducesMotion ? nil : .easeInOut(duration: UpdateBar.duration)
    }

    private func chooseArchives() {
        picker.choose { urls in
            state.enqueue(urls, from: .window)
        }
    }

    /// The height the queue takes below the title bar: the header's, and the list's below it.
    private var queueHeight: CGFloat {
        guard state.hasMultiple else { return MainWindow.minimumSize.height }
        return headerHeight + Self.listHeight(rows: listedItems.count, rowHeight: rowHeight)
    }

    /// The height the view takes where it isn't given one, as in previews: the window's as it
    /// first opens, or the queue's, below the title bar.
    private var idealHeight: CGFloat {
        state.items.isEmpty ? MainWindow.emptySize.height : Self.titleBarHeight + queueHeight
    }

    /// The archives listed below the header: all but the one it shows extracting, last first.
    private var listedItems: [ArchiveItem] {
        state.items.filter { $0.id != state.currentItem?.id }.reversed()
    }

    /// The height of the list's rows that show, `rowHeight` high: all of them, up to
    /// `maxVisibleRows`.
    static func listHeight(rows: Int, rowHeight: CGFloat) -> CGFloat {
        CGFloat(min(rows, maxVisibleRows)) * rowHeight
    }

    private var queueView: some View {
        VStack(spacing: 0) {
            Group {
                if let current = state.currentItem {
                    currentItemView(current)
                } else if let failure = onlyFailure {
                    failedItemView(failure.item, message: failure.message)
                } else if state.hasCompleted && !state.hasErrors {
                    // As far apart as a row's icon and name, which it lines up with above the list.
                    // Alone, as large as the empty window's words; above the list, as a status is.
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("All files extracted")
                            .font(state.hasMultiple ? .caption : .body)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                } else if state.hasCompleted {
                    dropMoreView
                }
            }
            // Above the list, as tall as what it shows, and no less than its minimum, at the left,
            // as the rows are. Alone, as tall as the window, in the middle.
            .padding(.vertical, state.hasMultiple ? 4 : 0)
            .frame(
                maxWidth: .infinity, minHeight: state.hasMultiple ? Self.minimumHeaderHeight : nil,
                maxHeight: state.hasMultiple ? nil : .infinity,
                alignment: state.hasMultiple ? .leading : .center
            )
            .fixedSize(horizontal: false, vertical: state.hasMultiple)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                headerHeight = height
            }

            if state.hasMultiple {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(listedItems) { item in
                            queueItemRow(item)
                            Divider()
                        }
                    }
                }
                // A row, measured whether or not there's room for any, as when archives are first
                // queued: the lazy stack lays out only the rows that show, and guesses at the rest.
                .background(alignment: .top) {
                    VStack(spacing: 0) {
                        queueItemRow(Self.sampleItem)
                        Divider()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        rowHeight = height
                    }
                }
                // Over the list's top, so the queue is as tall as the header and the rows.
                .overlay(alignment: .top) {
                    Divider()
                }
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
        }
    }

    private func currentItemView(_ item: ArchiveItem) -> some View {
        // Closer together above the list, where the header is shorter, and at the left, the bar
        // as wide as the window.
        VStack(alignment: state.hasMultiple ? .leading : .center, spacing: state.hasMultiple ? 4 : 8) {
            Text("Extracting \(item.filename)")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            progressBar(item.progress)
                .controlSize(state.hasMultiple ? .small : .regular)
                .frame(maxWidth: state.hasMultiple ? .infinity : 220)

            if let others = othersCaption {
                Text(others)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
    }

    /// How much of an archive has been read, or a bar that moves until its helper says.
    @ViewBuilder
    private func progressBar(_ progress: Double?) -> some View {
        if let progress {
            ProgressView(value: progress)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }

    /// The only archive, when it failed, and its error.
    private var onlyFailure: (item: ArchiveItem, message: String)? {
        guard !state.hasMultiple, let item = state.items.first,
            case .error(let message) = item.status
        else {
            return nil
        }
        return (item, message)
    }

    /// The only archive, which failed: its name, and its whole error, which can be copied.
    private func failedItemView(_ item: ArchiveItem, message: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "xmark.circle.fill")
                .font(.title)
                .foregroundStyle(.red)

            Text("Couldn't extract \(item.filename)")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
                .textSelection(.enabled)
        }
        .padding(.horizontal)
    }

    /// The other archives extracting and waiting, beside the one shown, if any.
    private var othersCaption: String? {
        var parts: [String] = []
        if state.extractingCount > 1 {
            parts.append("\(state.extractingCount - 1) more extracting")
        }
        if state.pendingCount > 0 {
            parts.append("\(state.pendingCount) in queue")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func queueItemRow(_ item: ArchiveItem) -> some View {
        HStack(spacing: 12) {
            statusIcon(for: item.status)

            Text(item.filename)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if item.status == .extracting {
                progressBar(item.progress)
                    .controlSize(.small)
                    .frame(width: 80)
            } else {
                statusLabel(for: item.status)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func statusIcon(for status: ArchiveItem.ItemStatus) -> some View {
        switch status {
            case .pending:
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
            case .extracting:
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.blue)
            case .success:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .error:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func statusLabel(for status: ArchiveItem.ItemStatus) -> some View {
        switch status {
            case .pending:
                Text("Pending")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .extracting:
                EmptyView()
            case .success:
                Text("Done")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .error(let message):
                // Cut to a line, the whole of it shows on hover.
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .help(message)
        }
    }
}

#Preview("Empty State") {
    ArchiveView(state: ArchivesState(), updates: .archives())
        .inMainWindow()
}

#Preview("Single Item Extracting") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive.zip"),
            status: .extracting,
            progress: 0.4
        )
    ]
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

#Preview("Multiple Items in Queue") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/photos.zip"),
            status: .extracting,
            progress: 0.7
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/documents.zip"),
            status: .extracting,
            progress: 0.2
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/videos.zip"),
            status: .pending
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/music.zip"),
            status: .pending
        ),
    ]
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

#Preview("All Completed Successfully") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive1.zip"),
            status: .success(destination: "/Users/test/Downloads/archive1")
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive2.zip"),
            status: .success(destination: "/Users/test/Downloads/archive2")
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive3.zip"),
            status: .success(destination: "/Users/test/Downloads/archive3")
        ),
    ]
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

#Preview("With Errors") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/success.zip"),
            status: .success(destination: "/Users/test/Downloads/success")
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/corrupted.zip"),
            status: .error("Archive is corrupted or invalid")
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/pending.zip"),
            status: .pending
        ),
    ]
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

#Preview("Single Item Failed") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/secret.zip"),
            status: .error("Password-protected archives aren't supported.")
        )
    ]
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

#Preview("Long Filename") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(
                fileURLWithPath:
                    "/Users/test/Downloads/this-is-a-very-long-filename-that-should-be-truncated-in-the-middle.zip"
            ),
            status: .extracting
        )
    ]
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

#Preview("Update Ready") {
    ArchiveView(state: ArchivesState(), updates: .archives(.readyToRestart(.next)))
        .inMainWindow()
}

#Preview("Update Available") {
    ArchiveView(state: ArchivesState(), updates: .archives(.available(.next, isDownloaded: false)))
        .inMainWindow()
}

#Preview("Update Ready While Extracting") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive.zip"),
            status: .extracting,
            progress: 0.4
        )
    ]
    return ArchiveView(state: state, updates: .archives(.readyToRestart(.next)))
        .inMainWindow()
}

#Preview("Update Ready After Extracting") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive1.zip"),
            status: .success(destination: "/Users/test/Downloads/archive1")
        ),
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/archive2.zip"),
            status: .success(destination: "/Users/test/Downloads/archive2")
        ),
    ]
    return ArchiveView(state: state, updates: .archives(.readyToRestart(.next)))
        .inMainWindow()
}

#Preview("Update Available With Errors") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/secret.zip"),
            status: .error("Password-protected archives aren't supported.")
        )
    ]
    return ArchiveView(state: state, updates: .archives(.available(.next, isDownloaded: false)))
        .inMainWindow()
}

#Preview("Large Queue") {
    let state = ArchivesState()
    state.items =
        [
            ArchiveItem(
                url: URL(fileURLWithPath: "/Users/test/Downloads/current.zip"),
                status: .extracting
            )
        ]
        + (1...30).map { i in
            ArchiveItem(
                url: URL(fileURLWithPath: "/Users/test/Downloads/file\(i).zip"),
                status: .pending
            )
        }
    return ArchiveView(state: state, updates: .archives())
        .inMainWindow()
}

extension View {
    /// The view at the main window's width, as tall as it takes, as the window shows it.
    fileprivate func inMainWindow() -> some View {
        frame(width: MainWindow.minimumSize.width)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension Updates {
    /// Archives' updates at `state`, without Sparkle, for previews.
    fileprivate static func archives(_ state: UpdateState = .idle) -> Updates {
        .preview(state, appName: "Archives", currentVersion: "0.1.0")
    }
}

extension UpdateRelease {
    /// A release after 0.1.0, with SparkleUI's sample notes, for previews.
    fileprivate static var next: UpdateRelease {
        var release = UpdateRelease.sample
        release.version = "0.2.0"
        return release
    }
}
