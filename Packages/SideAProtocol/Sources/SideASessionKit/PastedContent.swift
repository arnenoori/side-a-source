import Foundation
import SideAProtocol

extension TranscriptMessage {
    /// The text to show and compare: a user's with the tags Claude Code puts around a paste taken off (`PastedContent`),
    /// any other row's as it is.
    public var shownText: String? {
        guard role == .user, let text else { return text }
        return PastedContent.unwrapped(text, truncated: textTruncated)
    }
}
