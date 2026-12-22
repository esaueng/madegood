import WatchConnectivity
import XCTest

@testable import MadeGood

/// #418: WatchConnectivity calls the watch's reply and error handlers on a background
/// queue. A handler isolated to the main actor traps there, which crashes the test run.
@MainActor
final class PhoneMessageTests: XCTestCase {
    /// Answers `sendMessage` on a background queue, as `WCSession` does. A `WCSession`
    /// can't be created or subclassed usefully, and the call is an Objective-C message, so
    /// this only has to respond to the same selector.
    private final class BackgroundSession: NSObject {
        enum Answer {
            case reply([String: Any])
            case failure
        }

        private struct Call: @unchecked Sendable {
            let answer: Answer
            let reply: (([String: Any]) -> Void)?
            let failure: ((any Error) -> Void)?
        }

        let answer: Answer
        private(set) var sent: [[String: Any]] = []

        init(_ answer: Answer) { self.answer = answer }

        var session: WCSession { unsafeBitCast(self, to: WCSession.self) }

        @objc(sendMessage:replyHandler:errorHandler:)
        func sendMessage(
            _ message: [String: Any], replyHandler: (([String: Any]) -> Void)?,
            errorHandler: ((any Error) -> Void)?
        ) {
            sent.append(message)
            let call = Call(answer: answer, reply: replyHandler, failure: errorHandler)
            DispatchQueue.global().async {
                switch call.answer {
                case .reply(let reply): call.reply?(reply)
                case .failure: call.failure?(WCError(.notReachable))
                }
            }
        }
    }

    func testAReplyFromABackgroundQueueReachesTheMainActor() async {
        let answered = expectation(description: "answered")
        let fake = BackgroundSession(.reply(["answer": 42]))
        var answer: Int?
        PhoneMessage.send(
            ["question": true], over: fake.session,
            read: {
                XCTAssertFalse(Thread.isMainThread)
                return $0["answer"] as? Int
            },
            onReply: {
                XCTAssertTrue(Thread.isMainThread)
                answer = $0
                answered.fulfill()
            }, onFailure: { XCTFail("failed") })
        await fulfillment(of: [answered], timeout: 5)
        XCTAssertEqual(answer, 42)
        XCTAssertEqual(fake.sent.count, 1)
        XCTAssertEqual(fake.sent.first?["question"] as? Bool, true)
    }

    func testAnErrorFromABackgroundQueueReachesTheMainActor() async {
        let failed = expectation(description: "failed")
        let fake = BackgroundSession(.failure)
        PhoneMessage.send(
            [:], over: fake.session, read: { _ in }, onReply: { XCTFail("replied") },
            onFailure: {
                XCTAssertTrue(Thread.isMainThread)
                failed.fulfill()
            })
        await fulfillment(of: [failed], timeout: 5)
    }
}
