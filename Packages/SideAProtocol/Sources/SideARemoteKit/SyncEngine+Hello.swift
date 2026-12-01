import Foundation
import SideAProtocol

extension SyncEngine {
    /// Reads the Mac's hello again, for a change made from this phone that changes what the Mac offers (calls turned on or
    /// off): the events socket never says so, and the hello is otherwise read only when the link connects. Returns it, as
    /// the state it goes into is published a moment later and the caller may need it now.
    @discardableResult
    public func refreshHello() async throws -> Hello {
        let hello = try await client.hello(within: timing.hello)
        if hello.paired == true, hello != stored.hello {
            stored.hello = hello
            publish()
        }
        return hello
    }
}
