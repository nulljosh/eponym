import SwiftUI

extension ProPlan {
    static let app = ProPlan(
        name: "Eponym Pro", base: "com.heyitsmejosh.etyma.pro", firstVersion: "2.2.0", firstBuild: "202612181600",
        symbol: "point.3.connected.trianglepath.dotted",
        points: [("Word families: every word grown from the same root", "point.3.connected.trianglepath.dotted"),
                 ("Save as many words as you like", "bookmark.fill")],
        alwaysFree: "Looking up any word, its full origin, pronunciation and 10 saved words stay free.",
        privacy: URL(string: "https://eponym.jaybulb.com/privacy.html")!)
}

/// What is free and what is Pro.
enum ProLimit {
    static let freeSaves = 10

    /// The share sheet runs apart from the app and can't show the plans, so nothing is locked there.
    static func isOpen(_ isPro: Bool) -> Bool {
#if ACTION_EXTENSION
        true
#else
        isPro
#endif
    }

    /// Words already saved stay, whatever the count; only a new one past the limit needs Pro.
    static func canSave(count: Int, isPro: Bool) -> Bool { isOpen(isPro) || count < freeSaves }
}
