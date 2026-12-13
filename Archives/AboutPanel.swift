import AppKit

/// The standard About window, with links to support and the privacy policy between the version
/// and the copyright.
enum AboutPanel {
    static func show() {
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    /// "Support · Privacy Policy", centered, in the small system font, each name a link.
    static var credits: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .paragraphStyle: paragraph,
        ]

        let credits = NSMutableAttributedString()
        func append(_ string: String, _ more: [NSAttributedString.Key: Any]) {
            credits.append(NSAttributedString(string: string, attributes: attributes.merging(more) { $1 }))
        }
        append("Support", [.link: Links.support])
        append("  ·  ", [.foregroundColor: NSColor.secondaryLabelColor])
        append("Privacy Policy", [.link: Links.privacyPolicy])
        return credits
    }
}
