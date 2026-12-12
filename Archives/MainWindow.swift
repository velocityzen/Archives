import AppKit
import SwiftUI

/// Places the main window, and remembers where it's left while it's empty.
///
/// Empty, the window opens where it was last left empty, at that size, moved onto the screen
/// most of it is on wherever it's off that screen, and shrunk to fit it. The first time, SwiftUI
/// centers it at `emptySize`. Once archives are queued, by a drop or from Finder, it takes its
/// minimum size at the top right of the active screen, the one with the pointer, and where it
/// goes after that isn't remembered: the queue isn't emptied until the app quits. Only where the
/// user moves it is remembered, not where it's placed as it opens.
final class MainWindow {
    /// The size the empty window first opens at, centered.
    static let emptySize = CGSize(width: 250, height: 250)
    /// The content's minimum size, which the window takes as archives extract: 250 wide, which
    /// "Drop archives to extract" fits on one line in.
    static let minimumSize = CGSize(width: 250, height: 100)
    /// The space between the window and the active screen's top right corner as archives extract.
    static let margin: CGFloat = 16
    /// Where the empty window was last left: its frame, in screen coordinates.
    static let frameKey = "emptyWindowFrame"

    private let store: UserDefaults
    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    /// Whether the window is empty: where it's left is remembered only then.
    private var isEmpty = true
    /// Whether the window is being placed here, not moved by its user.
    private var isPlacing = false
    /// Where the window was placed as it opened, which it's kept at until it shows: SwiftUI
    /// places it after its content is in it, where it was placed here.
    private var openingFrame: CGRect?
    /// The height of the bar an update is offered in, below the content, while it shows.
    private var updateBarHeight: CGFloat = 0

    init(store: UserDefaults = .standard) {
        self.store = store
    }

    /// Takes the window the content is in and places it: where it was left, if it's empty;
    /// otherwise at the top right.
    func attach(_ window: NSWindow, isEmpty: Bool) {
        guard self.window !== window else { return }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.window = window
        self.isEmpty = isEmpty
        // Where it's left is kept here, which a frame kept for it by name would replace.
        window.setFrameAutosaveName("")
        openingFrame = nil
        if !isEmpty {
            showQueue()
        } else if let saved = savedFrame {
            place(Self.fitted(saved, onto: NSScreen.screens.map(\.visibleFrame), minimum: minimumFrame(of: window)))
        }
        // Without a queue, as they're posted: one posted as the window is placed is ignored.
        observers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowChanged() }
            }
        }
    }

    /// Puts the window at its minimum size at the top right of the active screen, as archives
    /// are queued.
    func showQueue() {
        isEmpty = false
        guard let window, let screen = Self.activeScreen ?? window.screen ?? NSScreen.main else { return }
        place(Self.topRight(of: screen.visibleFrame, size: minimumFrame(of: window), margin: Self.margin))
    }

    /// Makes room for the bar an update is offered in, `height` high, or none, below the content,
    /// its top where it is. As archives extract, the window takes the bar's height on or off, as
    /// it's at its minimum size or near it; empty, it only grows to its minimum, if it's smaller.
    func setUpdateBar(height: CGFloat) {
        let change = height - updateBarHeight
        updateBarHeight = height
        guard change != 0, let window else { return }
        let frame = window.frame
        let minimum = minimumFrame(of: window).height
        let newHeight = isEmpty ? max(frame.height, minimum) : max(frame.height + change, minimum)
        guard newHeight != frame.height else { return }
        place(CGRect(x: frame.minX, y: frame.maxY - newHeight, width: frame.width, height: newHeight))
    }

    /// The screen with the pointer.
    static var activeScreen: NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
    }

    /// `frame` moved onto the screen of `screens` most of it is on, the first if it's on none,
    /// wherever it's off that screen, and shrunk to fit it, though not below `minimum`.
    static func fitted(_ frame: CGRect, onto screens: [CGRect], minimum: CGSize) -> CGRect {
        func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
        guard let first = screens.first else { return frame }
        let most = screens.max { area($0.intersection(frame)) < area($1.intersection(frame)) }
        let screen = most.map { area($0.intersection(frame)) > 0 ? $0 : first } ?? first
        let width = max(minimum.width, min(frame.width, screen.width))
        let height = max(minimum.height, min(frame.height, screen.height))
        return CGRect(
            x: min(max(frame.minX, screen.minX), screen.maxX - width),
            y: min(max(frame.minY, screen.minY), screen.maxY - height),
            width: width,
            height: height)
    }

    /// A frame of `size` in the top right corner of `screen`, `margin` from each of its edges.
    static func topRight(of screen: CGRect, size: CGSize, margin: CGFloat) -> CGRect {
        CGRect(
            x: screen.maxX - margin - size.width,
            y: screen.maxY - margin - size.height,
            width: size.width,
            height: size.height)
    }

    private var savedFrame: CGRect? {
        guard let string = store.string(forKey: Self.frameKey) else { return nil }
        let frame = NSRectFromString(string)
        return frame.isEmpty ? nil : frame
    }

    /// The window's frame around content of the minimum size, and the bar an update is offered
    /// in, if it shows: the content is laid out below the title bar, which the window's content
    /// view reaches under.
    private func minimumFrame(of window: NSWindow) -> CGSize {
        let layout = window.contentLayoutRect.size
        return CGSize(
            width: Self.minimumSize.width + window.frame.width - layout.width,
            height: Self.minimumSize.height + updateBarHeight + window.frame.height - layout.height)
    }

    private func place(_ frame: CGRect) {
        guard let window else { return }
        isPlacing = true
        defer { isPlacing = false }
        window.setFrame(frame, display: true)
        if !window.isVisible {
            openingFrame = window.frame
        }
    }

    /// Keeps the window where it was placed until it shows, and then remembers where it's left
    /// while it's empty.
    private func windowChanged() {
        guard !isPlacing, let window else { return }
        guard window.isVisible else {
            if let openingFrame {
                place(openingFrame)
            }
            return
        }
        openingFrame = nil
        if isEmpty {
            store.set(NSStringFromRect(window.frame), forKey: Self.frameKey)
        }
    }
}

/// Hands the window it's in to `onWindow`, once it's in one.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(onWindow: onWindow)
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        let onWindow: (NSWindow) -> Void

        init(onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindow(window)
            }
        }
    }
}
