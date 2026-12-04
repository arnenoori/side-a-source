import Foundation
import SideARemoteShared
import SideASessionKit

extension Formatting {
    nonisolated static func duration(_ seconds: TimeInterval, exact: Bool = false) -> String? {
        SessionFormat.duration(seconds, exact: exact)
    }
}
