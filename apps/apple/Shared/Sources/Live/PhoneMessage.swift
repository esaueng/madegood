import Foundation
import WatchConnectivity

/// Sends a message from the watch to the iPhone and hands the answer to the main actor
/// (#418). WatchConnectivity calls the handlers on a background queue. A closure written in
/// a `@MainActor` type and given straight to `sendMessage` is isolated to the main actor and
/// traps when called there, even an empty one, so the watch's models send through this,
/// outside any actor.
enum PhoneMessage {
    /// Exactly one of `onReply` and `onFailure` runs, on the main actor. `read` takes what
    /// is needed from the reply where it arrives. `onFailure`: the message wasn't delivered,
    /// or it was and the reply was lost.
    static func send<Reply: Sendable>(
        _ message: [String: Any], over session: WCSession,
        read: @escaping @Sendable ([String: Any]) -> Reply,
        onReply: @escaping @MainActor @Sendable (Reply) -> Void,
        onFailure: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        session.sendMessage(
            message,
            replyHandler: { @Sendable reply in
                let reply = read(reply)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onReply(reply) }
                }
            },
            errorHandler: { @Sendable _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onFailure() }
                }
            })
    }
}
