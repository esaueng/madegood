#if MADEGOOD_VOYAGES
    import Foundation
    import Network
    import XCTest

    @testable import MadeGood

    /// The real links (#128) against servers on this device's loopback: a gateway's NMEA TCP
    /// server, NMEA sent over UDP, and a Signal K server's WebSocket.
    final class InstrumentLinkTests: XCTestCase {
        private let queue = DispatchQueue(label: "InstrumentLinkTests.server")
        private let sentence = "$IIDPT,8.2,0.5*4F\r\n"

        /// Events a link reported, and expectations met by them.
        private final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [InstrumentLinkEvent] = []
            let ready: XCTestExpectation
            let data: XCTestExpectation
            let failed: XCTestExpectation

            init() {
                ready = XCTestExpectation(description: "ready")
                data = XCTestExpectation(description: "data")
                data.assertForOverFulfill = false
                failed = XCTestExpectation(description: "failed")
            }

            func record(_ event: InstrumentLinkEvent) {
                lock.withLock { events.append(event) }
                switch event {
                case .ready: ready.fulfill()
                case .data: data.fulfill()
                case .failed: failed.fulfill()
                }
            }

            var payload: Data {
                lock.withLock {
                    events.reduce(into: Data()) { result, event in
                        if case .data(let data, _) = event { result.append(data) }
                    }
                }
            }

            var problems: [InstrumentLinkProblem] {
                lock.withLock {
                    events.compactMap { event in
                        if case .failed(let problem) = event { return problem }
                        return nil
                    }
                }
            }
        }

        private func listen(_ parameters: NWParameters, send: @escaping @Sendable (NWConnection) -> Void) throws -> (
            NWListener, UInt16
        ) {
            let listener = try NWListener(using: parameters, on: .any)
            let ready = expectation(description: "listening")
            listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
            listener.newConnectionHandler = { [queue] connection in
                connection.stateUpdateHandler = { state in if case .ready = state { send(connection) } }
                connection.start(queue: queue)
            }
            listener.start(queue: queue)
            wait(for: [ready], timeout: 5)
            return (listener, try XCTUnwrap(listener.port?.rawValue))
        }

        func testTCPReadsAGatewaysStreamUntilItCloses() throws {
            let sentence = sentence
            let (listener, port) = try listen(.tcp) { connection in
                connection.send(
                    content: Data(sentence.utf8), isComplete: true,
                    completion: .contentProcessed { _ in connection.cancel() })
            }
            defer { listener.cancel() }
            let recorder = Recorder()
            let link = ConnectionInstrumentLink(nmeaHost: "127.0.0.1", port: port)
            link.start(recorder.record)
            defer { link.cancel() }
            wait(for: [recorder.ready, recorder.data, recorder.failed], timeout: 10, enforceOrder: true)
            XCTAssertEqual(String(decoding: recorder.payload, as: UTF8.self), sentence)
            XCTAssertEqual(recorder.problems, [.closed])
        }

        func testTCPWithNothingListeningFails() throws {
            // A port that was free a moment ago.
            let (listener, port) = try listen(.tcp) { _ in }
            listener.cancel()
            let recorder = Recorder()
            let link = ConnectionInstrumentLink(nmeaHost: "127.0.0.1", port: port)
            link.start(recorder.record)
            defer { link.cancel() }
            wait(for: [recorder.failed], timeout: 15)
            XCTAssertTrue(recorder.payload.isEmpty)
            guard case .unreachable? = recorder.problems.first else {
                return XCTFail("\(recorder.problems)")
            }
        }

        func testUDPReceivesDatagramsSentToThisDevice() throws {
            let port = UInt16.random(in: 40_000...50_000)
            let recorder = Recorder()
            let link = UDPInstrumentLink(port: port)
            link.start(recorder.record)
            defer { link.cancel() }
            wait(for: [recorder.ready], timeout: 5)
            let sender = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .udp)
            sender.start(queue: queue)
            defer { sender.cancel() }
            sender.send(content: Data(sentence.utf8), completion: .idempotent)
            wait(for: [recorder.data], timeout: 5)
            XCTAssertEqual(String(decoding: recorder.payload, as: UTF8.self), sentence)
            XCTAssertEqual(recorder.problems, [])
        }

        func testUDPMakesRoomForANewSenderWhenFull() throws {
            let port = UInt16.random(in: 40_000...50_000)
            let recorder = Recorder()
            let link = UDPInstrumentLink(port: port)
            link.start(recorder.record)
            defer { link.cancel() }
            wait(for: [recorder.ready], timeout: 5)
            // As many flows as the link keeps, each from its own source port, then one more:
            // a gateway that restarted, say.
            var senders: [NWConnection] = []
            defer { senders.forEach { $0.cancel() } }
            for index in 0...UDPInstrumentLink.maxSenders {
                let sender = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .udp)
                sender.start(queue: queue)
                senders.append(sender)
                let sent = expectation(description: "sent \(index)")
                sender.send(content: Data("old\(index)\n".utf8), completion: .contentProcessed { _ in sent.fulfill() })
                wait(for: [sent], timeout: 5)
            }
            wait(for: [recorder.data], timeout: 5)
            let arrived = expectation(description: "the newest sender's data")
            let fresh = "$IIHDT,092.0,T*29\r\n"
            let newest = try XCTUnwrap(senders.last)
            DispatchQueue.global().async {
                for _ in 0..<50 where !String(decoding: recorder.payload, as: UTF8.self).contains(fresh) {
                    newest.send(content: Data(fresh.utf8), completion: .idempotent)
                    Thread.sleep(forTimeInterval: 0.1)
                }
                arrived.fulfill()
            }
            wait(for: [arrived], timeout: 10)
            XCTAssertTrue(String(decoding: recorder.payload, as: UTF8.self).contains(fresh))
            XCTAssertEqual(recorder.problems, [])
        }

        func testSignalKReadsWebSocketMessages() throws {
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            let delta = #"{"updates":[{"values":[{"path":"environment.depth.belowTransducer","value":8.2}]}]}"#
            let (listener, port) = try listen(parameters) { connection in
                let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
                let context = NWConnection.ContentContext(identifier: "delta", metadata: [metadata])
                connection.send(content: Data(delta.utf8), contentContext: context, completion: .idempotent)
            }
            defer { listener.cancel() }
            let recorder = Recorder()
            let url = try XCTUnwrap(InstrumentSource(kind: .signalK, host: "127.0.0.1", port: port).signalKURL)
            let link = ConnectionInstrumentLink(signalK: url)
            link.start(recorder.record)
            defer { link.cancel() }
            wait(for: [recorder.ready, recorder.data], timeout: 10, enforceOrder: true)
            XCTAssertEqual(String(decoding: recorder.payload, as: UTF8.self), delta, "one message, whole")
            XCTAssertEqual(recorder.problems, [])
        }
    }
#endif
