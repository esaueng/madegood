#if MADEGOOD_VOYAGES
    import Foundation
    import Network

    /// What a link reports. Events arrive on the link's own queue.
    enum InstrumentLinkEvent: Sendable {
        /// Connected (TCP, Signal K) or listening (UDP).
        case ready
        /// NMEA bytes, or one whole Signal K message; `endsMessage` for a UDP datagram or a
        /// WebSocket message.
        case data(Data, endsMessage: Bool)
        /// The link stopped; it won't report again.
        case failed(InstrumentLinkProblem)
    }

    enum InstrumentLinkProblem: Equatable, Sendable {
        /// The Local Network permission is off for MadeGood.
        case localNetworkDenied
        /// The gateway or server closed the connection.
        case closed
        /// Anything else: no route, refused, timed out, the port is taken.
        case unreachable(String)

        init(_ error: NWError) {
            // kDNSServiceErr_PolicyDenied: what Network reports when Local Network is off.
            if case .dns(let code) = error, code == -65570 {
                self = .localNetworkDenied
            } else {
                self = .unreachable(error.localizedDescription)
            }
        }
    }

    /// A connection to the instruments. `start` once; `cancel` stops it without a further
    /// event.
    protocol InstrumentLink: AnyObject, Sendable {
        func start(_ handler: @escaping @Sendable (InstrumentLinkEvent) -> Void)
        func cancel()
    }

    /// The local network only (Wi-Fi, or a wired adapter on the boat's network): never
    /// cellular, nor peer-to-peer Wi-Fi.
    private func localParameters(_ parameters: NWParameters) -> NWParameters {
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.includePeerToPeer = false
        return parameters
    }

    private func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        return tcp
    }

    /// A client connection: NMEA 0183 over TCP, or Signal K over a WebSocket.
    final class ConnectionInstrumentLink: InstrumentLink, @unchecked Sendable {
        private let connection: NWConnection
        private let messages: Bool
        private let queue = DispatchQueue(label: "app.madegood.instruments.link")
        private let lock = NSLock()
        private var handler: (@Sendable (InstrumentLinkEvent) -> Void)?

        /// NMEA 0183 from a gateway's TCP server.
        init(nmeaHost host: String, port: UInt16) {
            connection = NWConnection(
                host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any,
                using: localParameters(NWParameters(tls: nil, tcp: tcpOptions())))
            messages = false
        }

        /// A Signal K server's WebSocket stream.
        init(signalK url: URL) {
            let parameters = NWParameters(tls: nil, tcp: tcpOptions())
            let webSocket = NWProtocolWebSocket.Options()
            webSocket.autoReplyPing = true
            // A delta is small; a server's full model on connect is not.
            webSocket.maximumMessageSize = 4 << 20
            parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
            connection = NWConnection(to: .url(url), using: localParameters(parameters))
            messages = true
        }

        func start(_ handler: @escaping @Sendable (InstrumentLinkEvent) -> Void) {
            lock.withLock { self.handler = handler }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.send(.ready)
                    self.receive()
                case .waiting(let error), .failed(let error):
                    // Waiting would retry only when the network changes: fail, and let the
                    // feed retry on its schedule.
                    self.finish(InstrumentLinkProblem(error))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        func cancel() {
            lock.withLock { handler = nil }
            connection.cancel()
        }

        private func send(_ event: InstrumentLinkEvent) {
            lock.withLock { handler }?(event)
        }

        private func finish(_ problem: InstrumentLinkProblem) {
            let handler = lock.withLock {
                defer { self.handler = nil }
                return self.handler
            }
            connection.cancel()
            handler?(.failed(problem))
        }

        private func receive() {
            if messages {
                connection.receiveMessage { [weak self] data, context, _, error in
                    guard let self else { return }
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata
                    if metadata?.opcode == .close { return self.finish(.closed) }
                    if let data, !data.isEmpty, metadata?.opcode == .text || metadata?.opcode == .binary {
                        self.send(.data(data, endsMessage: true))
                    }
                    if let error { return self.finish(InstrumentLinkProblem(error)) }
                    self.receive()
                }
            } else {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) {
                    [weak self] data, _, isComplete, error in
                    guard let self else { return }
                    if let data, !data.isEmpty { self.send(.data(data, endsMessage: false)) }
                    if let error { return self.finish(InstrumentLinkProblem(error)) }
                    if isComplete { return self.finish(.closed) }
                    self.receive()
                }
            }
        }
    }

    /// NMEA 0183 a gateway sends to this iPhone over UDP: listens on the port.
    ///
    /// Datagrams sent to this iPhone's address arrive; broadcast ones need Apple's multicast
    /// networking entitlement, which the app doesn't have yet (docs/instruments.md).
    final class UDPInstrumentLink: InstrumentLink, @unchecked Sendable {
        private let port: UInt16
        private let queue = DispatchQueue(label: "app.madegood.instruments.udp")
        private let lock = NSLock()
        private var listener: NWListener?
        private var senders: [NWConnection] = []
        private var handler: (@Sendable (InstrumentLinkEvent) -> Void)?

        /// UDP flows kept at once.
        static let maxSenders = 16

        init(port: UInt16) { self.port = port }

        func start(_ handler: @escaping @Sendable (InstrumentLinkEvent) -> Void) {
            lock.withLock { self.handler = handler }
            let parameters = localParameters(NWParameters.udp)
            parameters.allowLocalEndpointReuse = true
            guard let port = NWEndpoint.Port(rawValue: port),
                let listener = try? NWListener(using: parameters, on: port)
            else {
                return finish(.unreachable("Can't listen on port \(self.port)."))
            }
            lock.withLock { self.listener = listener }
            listener.newConnectionHandler = { [weak self] sender in
                guard let self else { return sender.cancel() }
                // One flow per sending address and port; a few at a time on a boat. UDP
                // never says a sender went away (a gateway restarting gets a new port), so
                // past the limit the oldest flow goes rather than the newest.
                let (kept, dropped) = self.lock.withLock { () -> (Bool, NWConnection?) in
                    guard self.handler != nil else { return (false, nil) }
                    let oldest = self.senders.count >= Self.maxSenders ? self.senders.removeFirst() : nil
                    self.senders.append(sender)
                    return (true, oldest)
                }
                dropped?.cancel()
                guard kept else { return sender.cancel() }
                sender.start(queue: self.queue)
                self.receive(from: sender)
            }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.send(.ready)
                case .waiting(let error), .failed(let error): self?.finish(InstrumentLinkProblem(error))
                default: break
                }
            }
            listener.start(queue: queue)
        }

        func cancel() {
            let (listener, senders) = lock.withLock {
                handler = nil
                defer {
                    self.listener = nil
                    self.senders = []
                }
                return (self.listener, self.senders)
            }
            listener?.cancel()
            senders.forEach { $0.cancel() }
        }

        private func send(_ event: InstrumentLinkEvent) {
            lock.withLock { handler }?(event)
        }

        private func finish(_ problem: InstrumentLinkProblem) {
            let handler = lock.withLock { self.handler }
            cancel()
            handler?(.failed(problem))
        }

        private func receive(from sender: NWConnection) {
            sender.receiveMessage { [weak self] data, _, _, error in
                guard let self else { return }
                if let data, !data.isEmpty { self.send(.data(data, endsMessage: true)) }
                // A sender going away isn't the link failing: the listener keeps listening.
                guard error == nil else {
                    self.lock.withLock { self.senders.removeAll { $0 === sender } }
                    return sender.cancel()
                }
                self.receive(from: sender)
            }
        }
    }
#endif
