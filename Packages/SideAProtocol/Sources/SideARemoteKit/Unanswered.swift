import Foundation

/// A request on a connection the Mac had just taken, its pinned key checked, that the Mac never answered: Side A there
/// is running and stuck rather than asleep, closed or out of reach. Its main thread blocked does exactly this, while
/// the connections keep being accepted on their own queue.
extension URLError {
    static let unansweredKey = "SideAUnanswered"

    public static func unanswered(_ userInfo: [String: Any] = [:]) -> URLError {
        URLError(.timedOut, userInfo: userInfo.merging([unansweredKey: true]) { $1 })
    }

    public var isUnanswered: Bool { (userInfo[Self.unansweredKey] as? Bool) == true }
}
