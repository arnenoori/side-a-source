import Foundation
@testable import SideARemoteKit
import Testing

/// URLSession can call a ping's handler a second time when the socket closes under it (the Mac's call socket trapped on
/// it, #345). The first answer is the ping's; a second, at once or later from another thread, changes nothing.
@Test func aPingWhoseHandlerIsCalledTwiceAnswersOnce() async throws {
    try await URLSessionSocket.answered { handler in
        handler(nil)
        handler(URLError(.networkConnectionLost))
    }
    await #expect(throws: URLError.self) {
        try await URLSessionSocket.answered { handler in
            handler(URLError(.networkConnectionLost))
            handler(nil)
        }
    }
    try await URLSessionSocket.answered { handler in
        handler(nil)
        DispatchQueue.global().async { handler(URLError(.networkConnectionLost)) }
    }
}
