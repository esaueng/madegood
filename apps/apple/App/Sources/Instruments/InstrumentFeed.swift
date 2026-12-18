#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import WaterKit

    /// The time instrument readings are stamped and aged with: the wall clock at launch, moved
    /// on by a monotonic clock that keeps counting while the iPhone sleeps. Setting the
    /// iPhone's clock back or forward doesn't move it, so an old reading never looks new.
    struct InstrumentClock: Sendable {
        static let shared = InstrumentClock()

        let start: Date
        let startInstant: ContinuousClock.Instant

        init(start: Date = Date(), at startInstant: ContinuousClock.Instant = .now) {
            self.start = start
            self.startInstant = startInstant
        }

        static func now() -> Date { shared.date(at: .now) }

        func date(at instant: ContinuousClock.Instant) -> Date {
            let elapsed = startInstant.duration(to: instant).components
            return start.addingTimeInterval(Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18)
        }
    }

    /// The boat's instruments on the local network (#128): connects to the source set in
    /// Voyages > Instruments, keeps the latest reading of each kind, and reconnects after a
    /// failure, waiting 1, 2, 4... up to 30 seconds. The first connection to the local
    /// network asks for the Local Network permission.
    @MainActor @Observable
    final class InstrumentFeed {
        static let shared = InstrumentFeed()

        enum Status: Equatable {
            case off
            /// On, but the address or port isn't usable yet.
            case incomplete
            case connecting
            /// Connected (TCP, Signal K) or listening (UDP).
            case ready
            /// Failed; trying again at `at`.
            case retrying(InstrumentLinkProblem, at: Date)
        }

        private(set) var source: InstrumentSource
        private(set) var isEnabled: Bool
        private(set) var status: Status = .off
        private(set) var readings = InstrumentReadings()
        /// When data last arrived, readable or not.
        private(set) var lastData: Date?
        private(set) var received = 0
        private(set) var unreadable = 0

        @ObservationIgnored private let defaults: UserDefaults
        @ObservationIgnored private let makeLink: (InstrumentSource) -> (any InstrumentLink)?
        @ObservationIgnored private let now: () -> Date
        @ObservationIgnored private var link: (any InstrumentLink)?
        /// Counts links, so events from one already replaced are ignored.
        @ObservationIgnored private var generation = 0
        @ObservationIgnored private var stream = InstrumentStream(format: .nmea)
        @ObservationIgnored private var failures = 0
        @ObservationIgnored private var retryTask: Task<Void, Never>?

        init(
            defaults: UserDefaults = InstrumentFeed.defaultStorage,
            makeLink: @escaping (InstrumentSource) -> (any InstrumentLink)? = InstrumentFeed.link(for:),
            now: @escaping () -> Date = InstrumentClock.now
        ) {
            self.defaults = defaults
            self.makeLink = makeLink
            self.now = now
            source = InstrumentSource.load(from: defaults)
            isEnabled = defaults.bool(forKey: InstrumentSource.Key.enabled)
        }

        /// Saves the source and whether to connect, and reconnects if either changed.
        func update(source newSource: InstrumentSource, enabled: Bool) {
            guard newSource != source || enabled != isEnabled else { return }
            if newSource != source {
                // Another source: nothing from the last one counts for this one.
                readings = InstrumentReadings()
                lastData = nil
                received = 0
                unreadable = 0
            }
            source = newSource
            isEnabled = enabled
            newSource.save(to: defaults)
            defaults.set(enabled, forKey: InstrumentSource.Key.enabled)
            restart()
        }

        /// The app became active: connect if on and not connected, or retry a failure now
        /// (the next failure still waits longer than the last).
        func resume() {
            switch status {
            case .off: if isEnabled { restart() }
            case .retrying: connect()
            case .incomplete, .connecting, .ready: break
            }
        }

        private func restart() {
            disconnect()
            failures = 0
            guard isEnabled else {
                status = .off
                readings = InstrumentReadings()
                lastData = nil
                return
            }
            connect()
        }

        private func connect() {
            retryTask?.cancel()
            retryTask = nil
            guard source.isComplete, let link = makeLink(source) else {
                status = .incomplete
                return
            }
            generation += 1
            let generation = generation
            stream = InstrumentStream(format: source.kind == .signalK ? .signalK : .nmea)
            self.link = link
            status = .connecting
            link.start { [weak self] event in
                // In order, on the main queue.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handle(event, generation: generation) }
                }
            }
        }

        private func disconnect() {
            retryTask?.cancel()
            retryTask = nil
            link?.cancel()
            link = nil
            generation += 1
        }

        func handle(_ event: InstrumentLinkEvent, generation: Int) {
            guard generation == self.generation else { return }
            switch event {
            case .ready:
                status = .ready
            case .data(let data, let endsMessage):
                let samples = stream.receive(data, endsMessage: endsMessage)
                let time = now()
                lastData = time
                readings.update(with: samples, at: time)
                received = stream.received
                unreadable = stream.unreadable
                // Data, so the connection works: start the next retry from scratch.
                failures = 0
            case .failed(let problem):
                link = nil
                failures += 1
                let delay = Self.retryDelay(afterFailures: failures)
                status = .retrying(problem, at: now().addingTimeInterval(delay))
                retryTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    self?.connect()
                }
            }
        }

        /// Seconds to wait after `failures` failures in a row: 1, 2, 4... at most 30.
        nonisolated static func retryDelay(afterFailures failures: Int) -> TimeInterval {
            min(30, pow(2, Double(max(0, failures - 1))))
        }

        /// The current link's generation, for tests.
        var currentGeneration: Int { generation }

        nonisolated static func link(for source: InstrumentSource) -> (any InstrumentLink)? {
            #if DEBUG
                if DemoInstrumentLink.isRequested { return DemoInstrumentLink() }
            #endif
            switch source.kind {
            case .nmeaTCP: return ConnectionInstrumentLink(nmeaHost: source.trimmedHost, port: source.port)
            case .nmeaUDP: return UDPInstrumentLink(port: source.port)
            case .signalK: return source.signalKURL.map(ConnectionInstrumentLink.init(signalK:))
            }
        }

        /// The app's settings, or a throwaway set for a demo launch.
        nonisolated static var defaultStorage: UserDefaults {
            #if DEBUG
                if DemoInstrumentLink.isRequested, let demo = UserDefaults(suiteName: "demo-instruments") {
                    return demo
                }
            #endif
            return .standard
        }
    }
#endif
