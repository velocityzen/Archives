import AppKit
import SwiftUI

/// Places the main window, and remembers where it's left while it's empty.
///
/// Empty, the window opens where it was last left empty, at that size, moved onto the screen
/// most of it is on wherever it's off that screen, and shrunk to fit it. The first time, SwiftUI
/// centers it at `emptySize`. Once archives are queued, it takes its minimum width and the
/// queue's height. Opened from Finder, they put it at the top right of the active screen, the
/// one with the pointer, out of the way of what's on the screen. Dropped on it, or chosen in its
/// open panel, they leave its top left where it is. It then grows and shrinks with the queue, its
/// top where it is, no taller than its screen. Where it goes after that isn't remembered until
/// the queue empties, once its archives are all extracted and the app stays open: the window
/// then takes the size it was last left at empty, or its first, its top left where it is. Only
/// where the user moves it is remembered, not where it's placed.
///
/// As an update shows, the window grows at its bottom for the bar it shows in, its top where it
/// is, and it shrinks back as the update goes. Where it's left is remembered without the bar, and
/// it opens with room for the bar while one shows.
///
/// Each change here to the frame of a window that shows is animated, in `UpdateBar.duration`:
/// for the update bar, as archives are queued, as the queue grows and shrinks, and as it empties.
/// A user who asked for less motion gets each at once, and so does a window that doesn't show
/// yet, as it opens.
final class MainWindow {
    /// The size the empty window first opens at, centered.
    static let emptySize = CGSize(width: 250, height: 250)
    /// The content's minimum size, which the window takes as archives extract: 250 wide, which
    /// "Drop archives to extract" fits on one line in.
    static let minimumSize = CGSize(width: 250, height: 100)
    /// The space between the window and the active screen's top right corner as archives
    /// opened from Finder extract, and below the window as the queue grows.
    static let margin: CGFloat = 16
    /// Where the empty window was last left: its frame, in screen coordinates.
    static let frameKey = "emptyWindowFrame"

    private let store: UserDefaults
    /// Whether the user asked for less motion: the window then changes at once.
    private let reducesMotion: () -> Bool
    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    /// Whether the window is empty: where it's left is remembered only then.
    private var isEmpty = true
    /// Whether the window is being placed here, not moved by its user.
    private var isPlacing = false
    /// Where the window was placed as it opened, which it's kept at until it shows: SwiftUI
    /// places it after its content is in it, where it was placed here.
    private var openingFrame: CGRect?
    /// The height of the bar an update shows in, below the content, while it shows, or that the
    /// window grows or shrinks to.
    private var updateBarHeight: CGFloat = 0
    /// How many animations of the window's frame run: where it's left isn't remembered while one
    /// does, and a frame it's placed at ends them.
    private var resizes = 0
    /// The frame the window goes to while an animation runs, or was placed at during one.
    private var resizeTarget: CGRect?
    /// The height the queue takes below the title bar, above the update bar, as archives extract.
    private var queueHeight = MainWindow.minimumSize.height

    init(
        store: UserDefaults = .standard,
        reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.store = store
        self.reducesMotion = reducesMotion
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
        if !isEmpty, let frame = queueFrame(from: .elsewhere) {
            // As it opens, at once.
            place(frame)
        } else if let saved = savedFrame {
            let frame = withUpdateBar(saved)
            place(Self.fitted(frame, onto: NSScreen.screens.map(\.visibleFrame), minimum: minimumFrame(of: window)))
        }
        // Without a queue, as they're posted: one posted as the window is placed is ignored.
        observers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowChanged() }
            }
        }
    }

    /// Makes the window as wide as its minimum and as tall as the queue, as archives are queued
    /// from `source`, animated, and returns once it is. From elsewhere, such as Finder, it goes
    /// to the top right of the active screen. From the window, its top left stays where it is,
    /// unless its bottom would then be below its screen's, `margin` from it: it's moved up to
    /// there.
    func showQueue(from source: ArchiveItem.Source) async {
        isEmpty = false
        guard let frame = queueFrame(from: source) else { return }
        await resize(to: frame)
    }

    /// The window's frame as archives are queued from `source`: see `showQueue(from:)`.
    private func queueFrame(from source: ArchiveItem.Source) -> CGRect? {
        guard let window else { return nil }
        let width = minimumFrame(of: window).width
        switch source {
            case .elsewhere:
                guard let screen = (Self.activeScreen ?? window.screen ?? NSScreen.main)?.visibleFrame else {
                    return nil
                }
                let size = CGSize(width: width, height: queueFrameHeight(of: window, on: screen))
                return Self.topRight(of: screen, size: size, margin: Self.margin)
            case .window:
                guard let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return nil }
                // From where an animation that runs takes it, not where it's on the way.
                let frame = queueFrame(of: window, at: resizeTarget ?? window.frame, on: screen)
                return CGRect(x: frame.minX, y: frame.minY, width: width, height: frame.height)
        }
    }

    /// Makes the window as it is empty, as the queue empties, animated, and returns once it is:
    /// the size it was last left at empty, or the one it first opens at, with room for the update
    /// bar while one shows, its top left where it is, moved onto its screen wherever it's off it.
    /// Where it's left is remembered again.
    func showEmpty() async {
        guard !isEmpty, let window else { return }
        isEmpty = true
        // From where an animation that runs takes it, not where it's on the way.
        let top = resizeTarget ?? window.frame
        let size =
            savedFrame?.size ?? window.frameRect(forContentRect: CGRect(origin: .zero, size: Self.emptySize)).size
        let frame = withUpdateBar(
            CGRect(x: top.minX, y: top.maxY - size.height, width: size.width, height: size.height))
        let screens = [(window.screen ?? NSScreen.main)?.visibleFrame].compactMap { $0 }
        await resize(to: Self.fitted(frame, onto: screens, minimum: minimumFrame(of: window)))
    }

    /// Takes the height the queue takes below the title bar, `height`, as it changes: as archives
    /// extract, the window grows or shrinks to it, its top where it is, unless its bottom would
    /// then be below its screen's, `margin` from it: it's moved up to there. It's animated, and
    /// this returns once it is.
    func setQueue(height: CGFloat) async {
        queueHeight = max(height, Self.minimumSize.height)
        guard !isEmpty, let window, let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        // From where an animation that runs takes it, not where it's on the way.
        let current = resizeTarget ?? window.frame
        let frame = queueFrame(of: window, at: current, on: screen)
        guard frame != current else { return }
        await resize(to: frame)
    }

    /// Makes room for the bar an update shows in, `height` high, or none, below the content: the
    /// window grows or shrinks at its bottom, animated, its top where it is, and this returns once
    /// it has. As archives extract, the window is as tall as the queue and the bar; empty, it grows
    /// or shrinks by the bar, unless it's then off its screen's bottom: it's moved up to there.
    func setUpdateBar(height: CGFloat) async {
        guard height != updateBarHeight else { return }
        let change = height - updateBarHeight
        updateBarHeight = height
        guard let window, let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        // Where an animation that runs takes it, not where it's on the way.
        let frame = resizeTarget ?? window.frame
        guard isEmpty else {
            await resize(to: queueFrame(of: window, at: frame, on: screen))
            return
        }
        let grown = max(frame.height + change, minimumFrame(of: window).height)
        let bottom = max(frame.maxY - grown, min(frame.minY, screen.minY))
        await resize(to: CGRect(x: frame.minX, y: bottom, width: frame.width, height: grown))
    }

    /// `height`, no less than `minimum`, and no taller than `screen` with `margin` above and
    /// below it.
    static func capped(_ height: CGFloat, minimum: CGFloat, to screen: CGRect, margin: CGFloat) -> CGFloat {
        max(minimum, min(height, screen.height - 2 * margin))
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

    /// The window's frame around content of the minimum size, and the bar an update shows in, if
    /// it shows: the content is laid out below the title bar, which the window's content
    /// view reaches under.
    private func minimumFrame(of window: NSWindow) -> CGSize {
        let layout = window.contentLayoutRect.size
        return CGSize(
            width: Self.minimumSize.width + window.frame.width - layout.width,
            height: Self.minimumSize.height + updateBarHeight + window.frame.height - layout.height)
    }

    /// The window's height around the queue, and the bar an update shows in, if it shows,
    /// no taller than `screen` allows.
    private func queueFrameHeight(of window: NSWindow, on screen: CGRect) -> CGFloat {
        let titleBar = window.frame.height - window.contentLayoutRect.height
        return Self.capped(
            queueHeight + updateBarHeight + titleBar, minimum: minimumFrame(of: window).height, to: screen,
            margin: Self.margin)
    }

    /// The window's frame at `frame` made as tall as the queue, its top where it is, unless its
    /// bottom would then be below `screen`'s, `margin` from it: it's moved up to there.
    private func queueFrame(of window: NSWindow, at frame: CGRect, on screen: CGRect) -> CGRect {
        let height = queueFrameHeight(of: window, on: screen)
        guard height != frame.height else { return frame }
        let bottom = max(frame.maxY - height, screen.minY + Self.margin)
        return CGRect(x: frame.minX, y: bottom, width: frame.width, height: height)
    }

    /// Animates the window to `frame`, and returns once it's there, or placed elsewhere. A window
    /// that doesn't show, or a user who asked for less motion, gets it at once.
    private func resize(to frame: CGRect) async {
        guard let window else { return }
        guard window.isVisible, !reducesMotion() else {
            place(frame)
            return
        }
        resizes += 1
        resizeTarget = frame
        defer {
            resizes -= 1
            if resizes == 0 {
                resizeTarget = nil
            }
        }
        await withCheckedContinuation { continuation in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = UpdateBar.duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(frame, display: true)
            } completionHandler: {
                continuation.resume()
            }
        }
    }

    private func place(_ frame: CGRect) {
        guard let window else { return }
        isPlacing = true
        defer { isPlacing = false }
        if resizes > 0 {
            // The animation would set its frames over this one, but one of no length ends it.
            resizeTarget = frame
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                window.animator().setFrame(frame, display: true)
            }
        } else {
            window.setFrame(frame, display: true)
        }
        if !window.isVisible {
            openingFrame = window.frame
        }
    }

    /// `frame`, the window's without the update bar, grown at its bottom by the bar while one
    /// shows.
    private func withUpdateBar(_ frame: CGRect) -> CGRect {
        CGRect(
            x: frame.minX, y: frame.minY - updateBarHeight, width: frame.width,
            height: frame.height + updateBarHeight)
    }

    /// Keeps the window where it was placed until it shows, and then remembers where it's left
    /// while it's empty, once it's done changing for the update bar.
    private func windowChanged() {
        guard !isPlacing, resizes == 0, let window else { return }
        guard window.isVisible else {
            if let openingFrame {
                place(openingFrame)
            }
            return
        }
        openingFrame = nil
        if isEmpty {
            // Without the update bar, which it opens with room for only while one shows.
            let frame = window.frame
            let left = CGRect(
                x: frame.minX, y: frame.minY + updateBarHeight, width: frame.width,
                height: frame.height - updateBarHeight)
            store.set(NSStringFromRect(left), forKey: Self.frameKey)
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
