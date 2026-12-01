import Foundation
import Testing
@testable import SideADaemonKit

@Test func anAnswerFromALinkedComputerWithALengthThatIsNotAPlainNumberIsRefused() throws {
    func answer(_ length: String) -> Data { Data("HTTP/1.1 200 OK\r\nContent-Length: \(length)\r\n\r\nhello".utf8) }
    for length in ["-3", "+5", "5x", "0x5", "", "99999999999999999999"] {
        #expect(throws: PeerFailure.noAnswer, "Content-Length: \(length)") { try PeerHTTP.parse(answer(length), closed: false) }
        #expect(throws: PeerFailure.noAnswer, "Content-Length: \(length)") { try PeerHTTP.parse(answer(length), closed: true) }
    }
    #expect(try PeerHTTP.parse(answer("5"), closed: false)?.body == Data("hello".utf8))
    #expect(try PeerHTTP.parse(answer("9"), closed: false) == nil)
    #expect(try PeerHTTP.parse(Data("HTTP/1.1 204 No Content\r\n\r\n".utf8), closed: true)?.status == 204)
}
