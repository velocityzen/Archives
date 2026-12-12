import AppKit

/// The open panel a click on the empty window shows, in a window of its own: the main window
/// can be smaller than the panel.
///
/// It enables folders, to look in, and the files Archives extracts, by the longest extension
/// their names end with, as extracting goes by. Content types can't tell them: x.tar.xz takes
/// its type from xz, and a .xz alone isn't extracted.
final class ArchivePicker: NSObject, NSOpenSavePanelDelegate {
    private var panel: NSOpenPanel?

    /// Shows the panel, and passes the archives chosen in it to `open`. One that's showing, as a
    /// double click's second click finds it, is brought forward.
    func choose(then open: @escaping ([URL]) -> Void) {
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Extract"
        panel.delegate = self
        self.panel = panel
        panel.begin { [weak self] response in
            self?.panel = nil
            if response == .OK {
                open(panel.urls)
            }
        }
    }

    /// Whether the panel is showing.
    var isChoosing: Bool {
        panel != nil
    }

    nonisolated func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        Self.accepts(url)
    }

    /// A folder to look in, but not a package, such as an app; or a file Archives extracts.
    nonisolated static func accepts(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        if values?.isDirectory == true {
            return values?.isPackage != true
        }
        return ArchiveRegistry.isSupported(url: url)
    }
}
