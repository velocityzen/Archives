import Foundation

/// Where the Help menu, the About window and Settings send you, on 2dubs.com.
enum Links {
    /// The support form, with Archives chosen as its app: the form picks the app named by `app`.
    static let support = URL(string: "https://2dubs.com/support?app=Archives")!

    /// The privacy policy of 2DUBS, which covers its apps.
    static let privacyPolicy = URL(string: "https://2dubs.com/privacy-policy")!
}
