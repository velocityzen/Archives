import SwiftUI

struct ArchiveView: View {
    var state: ArchivesState
    var updates: Updates
    @State private var isTargeted = false
    @State private var picker = ArchivePicker()

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if state.items.isEmpty {
                    idleView
                } else {
                    queueView
                        .safeAreaPadding(.top, 32)
                }
            }
            .frame(minWidth: MainWindow.minimumSize.width, minHeight: MainWindow.minimumSize.height)

            if let offer = updates.offer {
                UpdateBar(offer: offer, update: updates.update, later: updates.later)
            }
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
            state.enqueue(supportedUrls)
            return true
        } isTargeted: { targeted in
            isTargeted = targeted
        }
    }

    private var idleView: some View {
        VStack(spacing: 16) {
            Image(systemName: "archivebox")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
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

    private func chooseArchives() {
        picker.choose { urls in
            state.enqueue(urls)
        }
    }

    private var headerHeight: CGFloat {
        state.hasMultiple ? 100 : .infinity
    }

    private var queueView: some View {
        VStack(spacing: 0) {
            Group {
                if let current = state.currentItem {
                    currentItemView(current)
                } else if let failure = onlyFailure {
                    failedItemView(failure.item, message: failure.message)
                } else if state.hasCompleted && !state.hasErrors {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("All files extracted")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                }
            }
            .frame(maxWidth: .infinity, maxHeight: headerHeight)

            if state.hasMultiple {
                Divider()

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(state.items.filter { $0.id != state.currentItem?.id }.reversed()) {
                            item in
                            queueItemRow(item)
                            Divider()
                        }
                    }
                }
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
        }
    }

    private func currentItemView(_ item: ArchiveItem) -> some View {
        VStack(spacing: 8) {
            Text("Extracting \(item.filename)")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            progressBar(item.progress)
                .frame(maxWidth: 220)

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
    ArchiveView(state: ArchivesState(), updates: Updates(starting: false))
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
    return ArchiveView(state: state, updates: Updates(starting: false))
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
    return ArchiveView(state: state, updates: Updates(starting: false))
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
    return ArchiveView(state: state, updates: Updates(starting: false))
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
    return ArchiveView(state: state, updates: Updates(starting: false))
}

#Preview("Single Item Failed") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/secret.zip"),
            status: .error("Password-protected archives aren't supported.")
        )
    ]
    return ArchiveView(state: state, updates: Updates(starting: false))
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
    return ArchiveView(state: state, updates: Updates(starting: false))
}

#Preview("Update Ready") {
    ArchiveView(state: ArchivesState(), updates: .offering(.ready(version: "0.2.0")))
}

#Preview("Update Available") {
    ArchiveView(state: ArchivesState(), updates: .offering(.available(version: "0.2.0")))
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
    return ArchiveView(state: state, updates: .offering(.ready(version: "0.2.0")))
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
    return ArchiveView(state: state, updates: .offering(.ready(version: "0.2.0")))
}

#Preview("Update Available With Errors") {
    let state = ArchivesState()
    state.items = [
        ArchiveItem(
            url: URL(fileURLWithPath: "/Users/test/Downloads/secret.zip"),
            status: .error("Password-protected archives aren't supported.")
        )
    ]
    return ArchiveView(state: state, updates: .offering(.available(version: "0.2.0")))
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
        + (1...10).map { i in
            ArchiveItem(
                url: URL(fileURLWithPath: "/Users/test/Downloads/file\(i).zip"),
                status: .pending
            )
        }
    return ArchiveView(state: state, updates: Updates(starting: false))
}

extension Updates {
    /// Updates that offer `offer`, without Sparkle, for previews.
    fileprivate static func offering(_ offer: UpdateOffer) -> Updates {
        let updates = Updates(starting: false)
        switch offer {
            case .ready(let version):
                updates.offerReady(version: version) {}
            case .available(let version):
                updates.offerAvailable(version: version)
        }
        return updates
    }
}
